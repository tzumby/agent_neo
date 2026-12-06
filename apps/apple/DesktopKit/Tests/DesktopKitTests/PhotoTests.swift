import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import AgentAPI
@testable import ChatCore

// Photos attached to a message (docs/photos.md): the same cases as the web
// app's where they overlap.

private func event(_ seq: Int, _ kind: String, _ json: String) throws -> AgentEvent {
    AgentEvent(seq: seq, kind: kind, data: try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
}

private let a = "0123456789abcdef0123456789abcdef"
private let b = "fedcba9876543210fedcba9876543210"

@Test func aPhotoIsSentAtASizeTheModelReadsAsItIsNeverEnlarged() {
    // A phone's 12 MP photo: within 1568 px and about 1.15 MP, its shape kept.
    let phone = Photos.fit(width: 4032, height: 3024)
    #expect(phone.width <= 1568 && phone.width * phone.height <= 1_150_000)
    #expect(abs(Double(phone.width) / Double(phone.height) - 4032.0 / 3024.0) < 0.01)
    let tall = Photos.fit(width: 1170, height: 2532)
    #expect(tall.height <= 1568 && tall.width * tall.height <= 1_150_000)
    #expect(Photos.fit(width: 800, height: 600) == (800, 600))
    #expect(Photos.fit(width: 0, height: 600) == (0, 0))
}

/// A JPEG as a phone takes it: 3000×2000 pixels, turned a quarter (EXIF
/// orientation 6), with where it was taken.
private func aPhoneJPEG() throws -> Data {
    let context = try #require(
        CGContext(
            data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(CGColor(red: 0.8, green: 0.6, blue: 0.4, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
    let image = try #require(context.makeImage())
    let out = NSMutableData()
    let destination = try #require(
        CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
    let properties: [CFString: Any] = [
        kCGImagePropertyOrientation: 6,
        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 45.5, kCGImagePropertyGPSLongitude: 73.6],
    ]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return out as Data
}

@Test func aPhotoIsShrunkUprightWithoutWhereItWasTaken() throws {
    let original = try aPhoneJPEG()
    let sent = try Photos.jpeg(from: original)
    let source = try #require(CGImageSourceCreateWithData(sent as CFData, nil))
    #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    let width = try #require((properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue)
    let height = try #require((properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue)
    // Turned upright (taller than wide), and small enough.
    #expect(height > width)
    #expect(max(width, height) <= 1568 && width * height <= 1_160_000)
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    #expect((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1 == 1)
    #expect(sent.count < original.count)
    #expect(throws: Photos.Failure.self) { try Photos.jpeg(from: Data("not an image".utf8)) }
}

@Test func theComposerOffersPhotosOnlyForAModelThatSeesThem() throws {
    let json = """
        {"busy":false,"desktop":"neo-agent","known_models":["zai-org/GLM-5.3","moonshotai/Kimi-K3"],"last_seq":10,
         "settings":{"allow_actions":false,"model":"zai-org/GLM-5.3"},"shell_tool":true,"version":"0.31.0",
         "photo_models":["claude-opus-5-5","moonshotai/Kimi-K3"]}
        """
    let status = try JSONDecoder().decode(AgentStatus.self, from: Data(json.utf8))
    #expect(status.takesPhotos)
    #expect(!status.seesPhotos)  // GLM-5.3
    #expect(status.photoModels?.contains("moonshotai/Kimi-K3") == true)
    // An older desktop: no photo_models, no paperclip.
    let olderJSON = """
        {"busy":false,"desktop":"neo-agent","known_models":["claude-opus-5-5"],"last_seq":10,
         "settings":{"allow_actions":false,"model":"claude-opus-5-5"},"shell_tool":true,"version":"0.30.0"}
        """
    let older = try JSONDecoder().decode(AgentStatus.self, from: Data(olderJSON.utf8))
    #expect(!older.takesPhotos && !older.seesPhotos)
}

@Test func aMessagesPhotosShowWithItQueuedOrSentOnlyAgentdsIds() throws {
    var timeline = ChatTimeline()
    timeline.apply(try event(1, "message.queued", #"{"id":"q1","text":"And these","images":["\#(b)"],"created":5}"#))
    timeline.apply(try event(2, "message", #"{"role":"user","text":"","task":"t1","images":["\#(a)","../../etc/passwd",7]}"#))
    guard case .user(let message) = try #require(timeline.items.first) else {
        Issue.record("not the user's message")
        return
    }
    #expect(message.images == [a])
    #expect(message.text.isEmpty)
    #expect(timeline.queued.first?.images == [b])
    // From the conversation's list too.
    let listed = try JSONDecoder().decode(
        QueuedMessage.self, from: Data(#"{"id":"q2","text":"","images":["\#(a)","nope"],"created":1}"#.utf8))
    #expect(listed.images == [a])
    #expect(PhotoID.path(a) == "/api/v1/images/\(a)")
}

@Test func aMessageCarriesPhotosOnlyWhenItHasSome() throws {
    let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(NewMessage("hi", .current))) as? [String: Any]
    #expect(plain?["images"] == nil)
    let with = try JSONSerialization.jsonObject(
        with: JSONEncoder().encode(NewMessage("", .current, images: [a]))) as? [String: Any]
    #expect(with?["images"] as? [String] == [a])
}

private func bodyOf(_ request: URLRequest) -> Data {
    request.httpBodyStream.map { stream -> Data in
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    } ?? request.httpBody ?? Data()
}

@MainActor
@Test func photosAreShrunkUploadedAndNamedByTheMessage() async throws {
    let stub = StubAgentd()
    let uploads = Counter()
    stub.on("POST /api/v1/uploads") { request in
        // Only JPEGs the app made go up.
        let body = bodyOf(request)
        guard request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg", body.starts(with: [0xFF, 0xD8, 0xFF])
        else { return StubAgentd.Reply(status: 415, body: #"{"error":"only JPEG and PNG photos can be attached"}"#) }
        return StubAgentd.Reply(status: 201, body: #"{"id":"\#(uploads.next() == 0 ? a : b)"}"#)
    }
    let sent = Counter()
    nonisolated(unsafe) var message: [String: Any] = [:]
    stub.on("POST /api/v1/sessions/main/messages") { request in
        message = (try? JSONSerialization.jsonObject(with: bodyOf(request)) as? [String: Any]) ?? [:]
        _ = sent.next()
        return StubAgentd.Reply(status: 202, body: #"{"task":"t9"}"#)
    }
    let store = ChatStore()
    let chat = store.conversation("main")
    await store.attach([try aPhoneJPEG(), try aPhoneJPEG()], to: "main", client: stub.client)
    #expect(chat.readyPhotos == [a, b])
    #expect(!chat.preparingPhotos)
    #expect(chat.photos.allSatisfy { $0.jpeg.map { $0.count < 400_000 } == true })
    // What can't be read comes off again, saying why.
    await store.attach([Data("not an image".utf8)], to: "main", client: stub.client)
    #expect(chat.photos.count == 2)
    #expect(store.notice?.contains("Couldn't read that image") == true)
    // At most eight a message.
    store.notice = nil
    await store.attach(Array(repeating: try aPhoneJPEG(), count: 7), to: "main", client: stub.client)
    #expect(chat.photos.count == Photos.perMessage)
    #expect(store.notice?.contains("8 photos at most") == true)
    // Its ✕.
    store.detach(chat.photos[0].id, from: "main")
    #expect(chat.photos.count == Photos.perMessage - 1)

    _ = try await stub.client.send("Add these to my inventory", session: "main", images: [a, b])
    #expect(message["images"] as? [String] == [a, b])
    #expect(message["text"] as? String == "Add these to my inventory")
}

/// A count shared with the stub's handlers.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}
