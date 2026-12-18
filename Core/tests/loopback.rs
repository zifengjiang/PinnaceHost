//! Both carriers over loopback sockets, with real TLS 1.3 and pinned keys.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use pinnace_core::identity::Identity;
use pinnace_core::input::InputEvent;
use pinnace_core::tls::{AcceptedKeys, client_config, server_config};
use pinnace_core::transport::{
    Carrier, Connection, Error, Listener, PathKind, accept_stream, connect, connect_quic, connect_stream, connect_tcp,
};
use pinnace_core::video::{VideoPacket, keyframe_and_sequence};
use pinnace_core::wire::{
    self, BOTTLE, Channel, Frame, MAX_ADMISSION_CONTROL, MAX_CLIENT_BLOB, Peer, SESSION_PING_AFTER, VIDEO_PART,
};
use tokio::net::TcpListener;

fn loopback() -> SocketAddr {
    "127.0.0.1:0".parse().unwrap()
}

fn host_and_client() -> (Identity, Identity) {
    (Identity::generate().unwrap(), Identity::generate().unwrap())
}

fn host_config(host: &Identity, accepts: AcceptedKeys) -> Arc<rustls::ServerConfig> {
    Arc::new(server_config(host, accepts).unwrap())
}

fn client_side(client: &Identity, host: &Identity) -> Arc<rustls::ClientConfig> {
    Arc::new(client_config(client, AcceptedKeys::only([host.key()])).unwrap())
}

fn control(payload: &[u8]) -> Frame {
    Frame::new(Channel::Control, payload.to_vec()).unwrap()
}

fn picture(keyframe: bool, sequence: u32, length: usize) -> Frame {
    let unit: Vec<u8> = (0..length).map(|index| (index as u32).wrapping_mul(2_654_435_761).to_be_bytes()[0]).collect();
    Frame::new(Channel::Video, VideoPacket::new(keyframe, sequence, 42, &[unit]).unwrap().encode()).unwrap()
}

/// A host's connection and a client's, over a byte stream that holds `buffer` bytes each way.
async fn stream_pair(buffer: usize) -> (Connection, Connection) {
    let (host, client) = host_and_client();
    let (host_io, client_io) = tokio::io::duplex(buffer);
    let (accepted, connected) = tokio::join!(
        accept_stream(host_io, loopback(), host_config(&host, AcceptedKeys::only([client.key()]))),
        connect_stream(client_io, loopback(), client_side(&client, &host))
    );
    (accepted.unwrap(), connected.unwrap())
}

/// A host's connection and a client's, over QUIC on loopback. The listener has to outlive them.
async fn quic_pair() -> (Listener, Connection, Connection) {
    let (host, client) = host_and_client();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = listener.local_addr();
    let (accepted, connected) = tokio::join!(listener.accept(), connect_quic(address, client_side(&client, &host)));
    (listener, accepted.unwrap(), connected.unwrap())
}

/// The client's next frame after the bottle a host sends first.
async fn after_bottle(connected: &mut Connection) -> Frame {
    loop {
        let frame = connected.recv().await.unwrap();
        if frame.channel != Channel::Bottle {
            return frame;
        }
    }
}

#[tokio::test]
async fn stream_carrier_pins_both_keys_and_exchanges_frames() {
    let (host, client) = host_and_client();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = listener.local_addr();

    let (accepted, connected) = tokio::join!(listener.accept(), connect_tcp(address, client_side(&client, &host)));
    let (mut accepted, mut connected) = (accepted.unwrap(), connected.unwrap());

    assert_eq!(accepted.carrier(), Carrier::Stream);
    assert_eq!((accepted.path_kind(), accepted.rtt()), (PathKind::Direct, None));
    assert_eq!(accepted.peer_key(), client.key());
    assert_eq!(connected.peer_key(), host.key());
    assert_eq!(accepted.peer(), Peer::Client);
    assert_eq!(connected.peer(), Peer::Host);

    let bottle = connected.recv().await.unwrap();
    assert_eq!(bottle.channel, Channel::Bottle);
    assert_eq!(bottle.bottle_text(), Some(BOTTLE));

    connected.send(control(b"from client")).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), control(b"from client"));

    accepted.send(control(b"from host")).await.unwrap();
    assert_eq!(connected.recv().await.unwrap(), control(b"from host"));
}

#[tokio::test]
async fn host_turns_away_a_client_by_key_and_admits_the_next() {
    let (host, client) = host_and_client();
    let stranger = Identity::generate().unwrap();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([stranger.key()]))).await.unwrap();
    let address = listener.local_addr();

    let rejected = connect_tcp(address, client_side(&client, &host)).await;
    assert!(rejected.is_err());

    let (accepted, connected) = tokio::join!(listener.accept(), connect_tcp(address, client_side(&stranger, &host)));
    assert!(connected.is_ok());
    assert_eq!(accepted.unwrap().peer_key(), stranger.key());
}

#[tokio::test]
async fn stream_carrier_runs_over_any_byte_stream() {
    let (host, client) = host_and_client();
    let (host_io, client_io) = tokio::io::duplex(64 * 1024);
    let server = host_config(&host, AcceptedKeys::only([client.key()]));

    let (accepted, connected) = tokio::join!(
        accept_stream(host_io, loopback(), server),
        connect_stream(client_io, loopback(), client_side(&client, &host))
    );
    let (mut accepted, connected) = (accepted.unwrap(), connected.unwrap());
    connected.send(control(b"tunnel")).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), control(b"tunnel"));
}

#[tokio::test]
async fn stream_carrier_sends_video_in_parts_with_replies_between_them() {
    // A stream that holds less than a part, so the writer is still inside the picture when the reply is sent.
    let (accepted, mut connected) = stream_pair(VIDEO_PART / 2).await;
    let video = picture(true, 0, VIDEO_PART * 40 + 123);
    let sender = accepted.sender();

    sender.send(video.clone()).await.unwrap();
    assert_eq!(sender.video_backlog(), video.payload.len());
    // Lets the writer start on the picture.
    tokio::task::yield_now().await;
    accepted.send(control(b"reply")).await.unwrap();

    // Sent after the picture, the reply arrives before it: it waited behind a part, not behind the picture.
    assert_eq!(after_bottle(&mut connected).await, control(b"reply"));
    assert_eq!(connected.recv().await.unwrap(), video);

    // Every part is out once the client has the picture, give or take the writer's last step.
    for _ in 0..100 {
        if sender.video_backlog() == 0 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(sender.video_backlog(), 0);
}

#[tokio::test]
async fn stream_carrier_takes_the_client_s_camera_video_in_parts() {
    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    accepted.admit();
    let long = picture(true, 0, 200_000);
    connected.send(long.clone()).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), long);
}

#[tokio::test]
async fn a_client_is_held_to_short_control_messages_until_it_is_let_in() {
    let long = control(&vec![7u8; MAX_ADMISSION_CONTROL + 1]);

    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    connected.send(long.clone()).await.unwrap();
    let refused = accepted.recv().await.unwrap_err();
    assert!(refused.is_protocol_error(), "{refused}");
    assert!(matches!(refused, Error::Wire(wire::Error::Oversize { channel: Channel::Control, .. })), "{refused}");

    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    accepted.admit();
    connected.send(long.clone()).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), long);

    // What a host may send is longer from the start.
    let (accepted, mut connected) = stream_pair(64 * 1024).await;
    accepted.send(long.clone()).await.unwrap();
    assert_eq!(after_bottle(&mut connected).await, long);
}

#[tokio::test]
async fn a_frame_on_a_channel_its_sender_never_uses_ends_the_connection() {
    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    connected.send(Frame::new(Channel::Audio, vec![7u8; 32]).unwrap()).await.unwrap();
    let refused = accepted.recv().await.unwrap_err();
    assert!(matches!(refused, Error::Wire(wire::Error::UnexpectedChannel(Channel::Audio))), "{refused}");

    let (accepted, mut connected) = stream_pair(64 * 1024).await;
    let key = InputEvent::Key { keysym: 0xFF0D, down: true }.encode();
    accepted.send(Frame::new(Channel::Input, key).unwrap()).await.unwrap();
    let refused = loop {
        match connected.recv().await {
            Ok(_) => continue,
            Err(error) => break error,
        }
    };
    assert!(matches!(refused, Error::Wire(wire::Error::UnexpectedChannel(Channel::Input))), "{refused}");
}

#[tokio::test]
async fn client_blobs_require_admission_and_respect_limit() {
    // Unadmitted client sending a blob is rejected immediately.
    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    connected.send(Frame::new(Channel::Blob, b"\x05\x00\x01a\x01".to_vec()).unwrap()).await.unwrap();
    let refused = accepted.recv().await.unwrap_err();
    assert!(matches!(refused, Error::Wire(wire::Error::UnexpectedChannel(Channel::Blob))), "{refused}");

    // Admitted client sending a blob succeeds on both stream and QUIC carriers.
    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    accepted.admit();
    let client_blob = Frame::new(Channel::Blob, b"\x05\x00\x04img1\x89PNG".to_vec()).unwrap();
    connected.send(client_blob.clone()).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), client_blob);

    let (_listener, mut accepted, connected) = quic_pair().await;
    accepted.admit();
    connected.send(client_blob.clone()).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), client_blob);

    // Admitted client exceeding `MAX_CLIENT_BLOB` is rejected at the frame header.
    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    accepted.admit();
    let too_big = Frame::new(Channel::Blob, vec![0xAA; MAX_CLIENT_BLOB + 1]).unwrap();
    let _ = connected.send(too_big).await;
    let refused = accepted.recv().await.unwrap_err();
    assert!(matches!(refused, Error::Wire(wire::Error::Oversize { channel: Channel::Blob, .. })), "{refused}");
}

#[tokio::test]
async fn pings_are_answered_on_both_carriers() {
    let (_accepted, mut connected) = stream_pair(64 * 1024).await;
    connected.send(Frame::ping(*b"stream!!")).await.unwrap();
    let pong = after_bottle(&mut connected).await;
    assert_eq!((pong.channel, &pong.payload[..]), (Channel::Pong, &b"stream!!"[..]));

    let (_listener, _accepted, mut connected) = quic_pair().await;
    connected.send(Frame::ping(*b"quic!!!!")).await.unwrap();
    let pong = after_bottle(&mut connected).await;
    assert_eq!((pong.channel, &pong.payload[..]), (Channel::Pong, &b"quic!!!!"[..]));
}

#[tokio::test]
async fn a_session_pings_after_two_idle_seconds() {
    let (accepted, mut connected) = stream_pair(64 * 1024).await;
    accepted.enter_session();
    connected.enter_session();
    let entered = Instant::now();
    // Neither end sends anything, so each pings. A pong counts as sending, so when the host's ping arrives first the
    // client's own ping waits a full period more: its pong can take up to two periods.
    let pong = tokio::time::timeout(SESSION_PING_AFTER * 3, after_bottle(&mut connected)).await.expect("a pong in time");
    assert_eq!(pong.channel, Channel::Pong);
    assert!(entered.elapsed() >= SESSION_PING_AFTER - Duration::from_millis(100), "{:?}", entered.elapsed());
}

#[tokio::test]
async fn quic_carrier_moves_control_video_audio_and_pointer_events() {
    let (_listener, mut accepted, mut connected) = quic_pair().await;
    assert_eq!(connected.carrier(), Carrier::Quic);
    assert_eq!(accepted.carrier(), Carrier::Quic);
    assert_eq!((accepted.path_kind(), connected.path_kind()), (PathKind::Direct, PathKind::Direct));
    assert!(connected.rtt().is_some());
    assert_eq!((accepted.peer(), connected.peer()), (Peer::Client, Peer::Host));

    let pointer = Frame::new(Channel::Input, InputEvent::Pointer { x: 0.5, y: 0.25, buttons: 0 }.encode()).unwrap();
    // The client's video is its camera's.
    let from_client = [control(b"quic control"), pointer.clone(), pointer.clone(), picture(true, 0, 3000)];
    for frame in &from_client {
        connected.send(frame.clone()).await.unwrap();
    }
    let mut received = Vec::new();
    for _ in &from_client {
        received.push(accepted.recv().await.unwrap());
    }
    assert_eq!(received.iter().filter(|frame| **frame == pointer).count(), 2);
    assert!(received.contains(&from_client[0]));
    assert!(received.contains(&from_client[3]));

    let from_host = [picture(true, 0, 3000), Frame::new(Channel::Audio, vec![7u8; 32]).unwrap(), control(b"reply")];
    for frame in &from_host {
        accepted.send(frame.clone()).await.unwrap();
    }
    let mut received = Vec::new();
    for _ in &from_host {
        received.push(after_bottle(&mut connected).await);
    }
    for frame in &from_host {
        assert!(received.contains(frame), "missing a {:?} frame", frame.channel);
    }
}

#[tokio::test]
async fn quic_carrier_hands_video_on_in_sequence_order() {
    let (_listener, accepted, mut connected) = quic_pair().await;
    // A long keyframe, then short pictures whose streams finish before its own does.
    let pictures = [picture(true, 0, 3 << 20), picture(false, 1, 200), picture(false, 2, 200), picture(false, 3, 200)];
    for frame in &pictures {
        accepted.send(frame.clone()).await.unwrap();
    }
    for expected in &pictures {
        let frame = after_bottle(&mut connected).await;
        assert_eq!(keyframe_and_sequence(&frame.payload), keyframe_and_sequence(&expected.payload));
        assert_eq!(&frame, expected);
    }
    let sender = accepted.sender();
    for _ in 0..100 {
        if sender.video_backlog() == 0 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(sender.video_backlog(), 0);
}

#[tokio::test]
async fn quic_carrier_takes_each_end_s_datagrams_only() {
    // Audio is the host's to send: from a client it ends the connection.
    let (_listener, mut accepted, connected) = quic_pair().await;
    connected.send(Frame::new(Channel::Audio, vec![7u8; 32]).unwrap()).await.unwrap();
    let refused = accepted.recv().await.unwrap_err();
    assert!(refused.is_protocol_error(), "{refused}");
    assert!(matches!(refused, Error::Wire(wire::Error::UnexpectedChannel(Channel::Audio))), "{refused}");
}

#[tokio::test]
async fn connect_prefers_quic_when_both_carriers_answer() {
    let (host, client) = host_and_client();
    let mut listener = Listener::bind(loopback(), host_config(&host, AcceptedKeys::only([client.key()]))).await.unwrap();
    let address = listener.local_addr();

    let (accepted, connected) = tokio::join!(listener.accept(), connect(address, client_side(&client, &host)));
    assert_eq!(connected.unwrap().carrier(), Carrier::Quic);
    assert!(accepted.is_some());
}

#[tokio::test]
async fn connect_falls_back_to_the_stream_carrier_when_only_tcp_answers() {
    let (host, client) = host_and_client();
    let server = host_config(&host, AcceptedKeys::only([client.key()]));
    let raw = TcpListener::bind(loopback()).await.unwrap();
    let address = raw.local_addr().unwrap();

    let serve = async {
        let (tcp, peer) = raw.accept().await.unwrap();
        accept_stream(tcp, peer, server).await
    };
    let (accepted, connected) = tokio::join!(serve, connect(address, client_side(&client, &host)));
    let connected = connected.unwrap();
    assert_eq!(connected.carrier(), Carrier::Stream);
    assert_eq!(connected.address(), address);
    assert_eq!(accepted.unwrap().peer_key(), client.key());
}

#[tokio::test]
async fn stylus_input_events_cross_reliably_on_both_carriers() {
    let stylus = Frame::new(
        Channel::Input,
        InputEvent::Stylus {
            x: 0.4,
            y: 0.6,
            pressure: 0.85,
            tilt_x: -0.25,
            tilt_y: 0.5,
            buttons: 0b001,
            phase: pinnace_core::input::StylusPhase::Move,
        }
        .encode(),
    )
    .unwrap();

    let (mut accepted, connected) = stream_pair(64 * 1024).await;
    accepted.admit();
    accepted.enter_session();
    connected.enter_session();
    connected.send(stylus.clone()).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), stylus);

    let (_listener, mut accepted, connected) = quic_pair().await;
    accepted.admit();
    accepted.enter_session();
    connected.enter_session();
    connected.send(stylus.clone()).await.unwrap();
    assert_eq!(accepted.recv().await.unwrap(), stylus);
}

#[tokio::test]
async fn try_send_audio_crosses_both_carriers_at_pcm_mtu_size() {
    let pcm_framed = Frame::new(Channel::Audio, vec![0x5A; 984]).unwrap();

    let (accepted_stream, mut connected_stream) = stream_pair(64 * 1024).await;
    accepted_stream.try_send_audio(pcm_framed.clone()).unwrap();
    assert_eq!(after_bottle(&mut connected_stream).await, pcm_framed);

    let (_listener, accepted_quic, mut connected_quic) = quic_pair().await;
    accepted_quic.try_send_audio(pcm_framed.clone()).unwrap();
    assert_eq!(after_bottle(&mut connected_quic).await, pcm_framed);

    let oversized = Frame::new(Channel::Audio, vec![0x5A; 1196]).unwrap();
    assert!(matches!(accepted_quic.try_send_audio(oversized), Err(Error::DatagramTooLarge(_))));
}

#[tokio::test]
async fn try_send_audio_reliable_crosses_both_carriers_above_datagram_mtu() {
    let make_audio = |seq: u8| {
        let mut payload = vec![seq; 3864];
        payload[0] = 0x50;
        payload[1] = 0x41;
        payload[2] = seq;
        Frame::new(Channel::Audio, payload).unwrap()
    };

    // Stream carrier: 50 ordered 20 ms (3864 B) frames.
    let (accepted_stream, mut connected_stream) = stream_pair(256 * 1024).await;
    for seq in 0u8..50 {
        accepted_stream.try_send_audio_reliable(make_audio(seq)).unwrap();
    }
    for seq in 0u8..50 {
        assert_eq!(after_bottle(&mut connected_stream).await, make_audio(seq));
    }

    // QUIC carrier: 50 ordered 20 ms (3864 B) reliable frames interleaved with 1 MiB video, plus mode switching
    // back to datagram and back to reliable on the same connection.
    let (_listener, accepted_quic, mut connected_quic) = quic_pair().await;
    let big_video = picture(true, 0, 1 << 20);
    accepted_quic.send(big_video.clone()).await.unwrap();
    for seq in 0u8..50 {
        accepted_quic.try_send_audio_reliable(make_audio(seq)).unwrap();
    }
    let mut got_video = false;
    let mut got_audio: Vec<u8> = Vec::new();
    while got_audio.len() < 50 || !got_video {
        let frame = after_bottle(&mut connected_quic).await;
        match frame.channel {
            Channel::Video => {
                assert_eq!(frame, big_video);
                got_video = true;
            }
            Channel::Audio => {
                assert_eq!(frame.payload.len(), 3864);
                got_audio.push(frame.payload[2]);
            }
            other => panic!("unexpected channel {other:?}"),
        }
    }
    assert_eq!(got_audio, (0u8..50).collect::<Vec<_>>());

    // Switch to datagram then back to reliable on the same QUIC connection.
    let dgram = Frame::new(Channel::Audio, vec![0x77; 984]).unwrap();
    accepted_quic.try_send_audio(dgram.clone()).unwrap();
    assert_eq!(after_bottle(&mut connected_quic).await, dgram);

    accepted_quic.try_send_audio_reliable(make_audio(99)).unwrap();
    assert_eq!(after_bottle(&mut connected_quic).await, make_audio(99));
}

#[tokio::test]
async fn client_cannot_open_reliable_audio_uni_stream() {
    let (_listener, mut accepted, connected) = quic_pair().await;
    let bogus = Frame::new(Channel::Audio, vec![0x5A; 3864]).unwrap();
    connected.try_send_audio_reliable(bogus).unwrap();
    let refused = accepted.recv().await.unwrap_err();
    assert!(refused.is_protocol_error(), "{refused}");
    assert!(matches!(refused, Error::Wire(wire::Error::UnexpectedChannel(Channel::Audio))), "{refused}");
}
