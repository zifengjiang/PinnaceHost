import Foundation
import PinnaceCore
import Testing

/// The Rust core as the apps will call it: a host listening on loopback, a client connecting by the host's key, and
/// frames crossing both ways from Swift's own executors.
struct BindingTests {
  @Test func framesCrossBothWays() async throws {
    let host = try Identity.generate()
    let client = try Identity.generate()
    let listener = try await Listener.bind(identity: host, port: 0)
    async let accepting = listener.accept()
    let connected = try await connect(identity: client, host: "localhost", port: listener.port(), hostKey: host.key())
    let accepted = try await accepting

    #expect(connected.carrier() == .quic)
    #expect(accepted.peerKey() == client.key())
    #expect(try await connected.recv().channel == .bottle)

    let request = Frame(channel: .control, payload: Data("hello from the phone".utf8))
    try await connected.send(frame: request)
    #expect(try await accepted.recv() == request)

    accepted.admit()
    let reply = Frame(channel: .control, payload: Data(repeating: 7, count: 300_000))
    try await accepted.send(frame: reply)
    #expect(try await connected.recv() == reply)

    async let waiting = accepted.recv()
    try await Task.sleep(for: .milliseconds(100))
    accepted.close()
    do {
      _ = try await waiting
      Issue.record("recv went on after close")
    } catch PinnaceError.Closed {}
    listener.close()
  }

  @Test func aWrongHostKeyIsRefused() async throws {
    let listener = try await Listener.bind(identity: Identity.generate(), port: 0)
    await #expect(throws: PinnaceError.self) {
      try await connect(
        identity: Identity.generate(), host: "127.0.0.1", port: listener.port(), hostKey: Identity.generate().key()
      )
    }
  }

  @Test func anIdentityComesBackFromDer() throws {
    let identity = try Identity.generate()
    let again = try Identity.fromDer(certificate: identity.certificate(), privateKey: identity.privateKey())
    #expect(again.key() == identity.key())
  }

  @Test func clientBlobsRequireAdmissionOverQuic() async throws {
    let host = try Identity.generate()
    let client = try Identity.generate()
    let listener = try await Listener.bind(identity: host, port: 0)
    defer { listener.close() }

    // Unadmitted client sending a blob is rejected by the host.
    async let accepting1 = listener.accept()
    let c1 = try await connect(identity: client, host: "localhost", port: listener.port(), hostKey: host.key())
    let a1 = try await accepting1
    #expect(try await c1.recv().channel == .bottle)
    let blobPayload = Data([0x05, 0x00, 0x04]) + Data("img1".utf8) + Data([0x89, 0x50, 0x4E, 0x47])
    try await c1.send(frame: Frame(channel: .blob, payload: blobPayload))
    do {
      _ = try await a1.recv()
      Issue.record("unadmitted client blob should have failed")
    } catch is PinnaceError {}
    a1.close()
    c1.close()

    // Admitted client sending a blob over QUIC succeeds.
    async let accepting2 = listener.accept()
    let c2 = try await connect(identity: client, host: "localhost", port: listener.port(), hostKey: host.key())
    let a2 = try await accepting2
    #expect(try await c2.recv().channel == .bottle)
    a2.admit()
    let clientBlob = Frame(channel: .blob, payload: blobPayload)
    try await c2.send(frame: clientBlob)
    #expect(try await a2.recv() == clientBlob)
    a2.close()
    c2.close()
  }

  @Test func stylusInputFrameCrossesOverQuic() async throws {
    let host = try Identity.generate()
    let client = try Identity.generate()
    let listener = try await Listener.bind(identity: host, port: 0)
    defer { listener.close() }

    async let accepting = listener.accept()
    let connected = try await connect(identity: client, host: "localhost", port: listener.port(), hostKey: host.key())
    let accepted = try await accepting
    #expect(try await connected.recv().channel == .bottle)

    accepted.admit()
    accepted.enterSession()
    connected.enterSession()

    // 23-byte InputEvent.stylus payload: kind(1) + x,y,pressure,tiltX,tiltY(20) + buttons(1) + phase(1).
    var payload = Data([0x05])
    for value in [Float(0.5), Float(0.25), Float(0.75), Float(-0.25), Float(0.5)] {
      var big = value.bitPattern.bigEndian
      withUnsafeBytes(of: &big) { payload.append(contentsOf: $0) }
    }
    payload.append(contentsOf: [0x01, 0x02])
    #expect(payload.count == 23)

    let frame = Frame(channel: .input, payload: payload)
    try await connected.send(frame: frame)
    #expect(try await accepted.recv() == frame)

    accepted.close()
    connected.close()
  }

  @Test func trySendAudioCrossesOverQuicAtPcmMtuSize() async throws {
    let host = try Identity.generate()
    let client = try Identity.generate()
    let listener = try await Listener.bind(identity: host, port: 0)
    defer { listener.close() }

    async let accepting = listener.accept()
    let connected = try await connect(identity: client, host: "localhost", port: listener.port(), hostKey: host.key())
    let accepted = try await accepting
    #expect(try await connected.recv().channel == .bottle)

    accepted.admit()
    accepted.enterSession()
    connected.enterSession()

    let pcmFramed = Data(repeating: 0x5A, count: 984)
    try accepted.trySendAudio(payload: pcmFramed)
    let received = try await connected.recv()
    #expect(received.channel == .audio)
    #expect(received.payload == pcmFramed)

    accepted.close()
    connected.close()
  }

  @Test func trySendAudioReliableCrossesOverQuicAboveDatagramMtu() async throws {
    let host = try Identity.generate()
    let client = try Identity.generate()
    let listener = try await Listener.bind(identity: host, port: 0)
    defer { listener.close() }

    async let accepting = listener.accept()
    let connected = try await connect(identity: client, host: "localhost", port: listener.port(), hostKey: host.key())
    let accepted = try await accepting
    #expect(try await connected.recv().channel == .bottle)

    accepted.admit()
    accepted.enterSession()
    connected.enterSession()

    for seq in UInt8(0)..<10 {
      var payload = Data(repeating: seq, count: 3864)
      payload[0] = 0x50
      payload[1] = 0x41
      payload[2] = seq
      try accepted.trySendAudioReliable(payload: payload)
    }

    for seq in UInt8(0)..<10 {
      let received = try await connected.recv()
      #expect(received.channel == .audio)
      #expect(received.payload.count == 3864)
      #expect(received.payload[2] == seq)
    }

    accepted.close()
    connected.close()
  }
}
