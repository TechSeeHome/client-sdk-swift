/*
 * Copyright 2026 LiveKit
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import CoreVideo
import Foundation
@testable import LiveKit
import LiveKitWebRTC
import Testing

/// The idle resend of a screen share must only ever resend a frame the processor accepted when it was captured.
/// A processor that hides frames (a privacy filter) would otherwise let a frame it dropped, or never saw, out later.
@Suite(.tags(.media))
struct IdleResendProcessorTests {
    @Test func aFrameTheProcessorDroppedIsNeverResent() throws {
        let rig = Rig()
        let shown = try makePixelBuffer()
        let hidden = try makePixelBuffer()
        rig.capture(shown)
        rig.processor.isHiding = true
        rig.capture(hidden)
        rig.processor.isHiding = false
        rig.idleTicks(3)

        #expect(rig.sink.buffers.allSatisfy { $0 !== hidden })
        #expect(rig.sink.buffers.last === shown) // the static screen keeps its last accepted frame alive
    }

    @Test func aFrameSkippedWhileBusyIsProcessedWhenItArrivesNotWhenItIsResent() throws {
        let rig = Rig()
        let shown = try makePixelBuffer()
        let hidden = try makePixelBuffer()
        rig.processor.blocksNextFrame = true
        rig.captureWithoutWaiting(shown)
        try rig.processor.waitUntilBlocked() // `shown` is being processed: the capturer is busy
        rig.processor.isHiding = true
        rig.captureWithoutWaiting(hidden) // arrives while busy
        rig.processor.release.signal()
        rig.drain()
        rig.processor.isHiding = false
        rig.idleTicks(3)

        #expect(rig.processor.seen.contains { $0 === hidden }) // judged while still hidden
        #expect(rig.sink.buffers.allSatisfy { $0 !== hidden })
        #expect(rig.sink.buffers.last === shown)
    }

    @Test func aStaticScreenEndsOnTheFrameThatArrivedWhileBusy() throws {
        let rig = Rig()
        let first = try makePixelBuffer()
        let last = try makePixelBuffer()
        rig.processor.blocksNextFrame = true
        rig.captureWithoutWaiting(first)
        try rig.processor.waitUntilBlocked()
        rig.captureWithoutWaiting(last)
        rig.processor.release.signal()
        rig.drain()
        #expect(rig.sink.buffers.count == 2)
        #expect(rig.sink.buffers.last === last)

        rig.idleTicks(2)
        #expect(rig.sink.buffers.count == 3)
        #expect(rig.sink.buffers.last === last) // resent: an allowed frame still goes out while static
    }

    @Test func aFreshFrameIsNotResentOnTheFirstTick() throws {
        let rig = Rig()
        try rig.capture(makePixelBuffer())
        rig.idleTicks(1)
        #expect(rig.sink.buffers.count == 1)
        rig.idleTicks(1)
        #expect(rig.sink.buffers.count == 2)
    }

    @Test func aFrameQueuedBehindAnotherIsNotDeliveredAfterANewerOne() throws {
        let rig = Rig()
        let first = try makePixelBuffer()
        let second = try makePixelBuffer()
        let third = try makePixelBuffer()
        let queueGate = rig.holdProcessingQueue() // both frames arrive before either is processed
        rig.processor.blocksNextFrame = true
        rig.captureWithoutWaiting(first)
        rig.captureWithoutWaiting(second)
        queueGate.signal()
        try rig.processor.waitUntilBlocked()
        rig.captureWithoutWaiting(third)
        rig.processor.release.signal()
        rig.drain()
        rig.idleTicks(2)

        #expect(rig.sink.buffers.map(ObjectIdentifier.init) == [first, third, third].map(ObjectIdentifier.init))
    }

    @Test func aFrameInFlightAtStopIsNeitherKeptNorFollowedByItsPendingFrame() async throws {
        let rig = Rig()
        let first = try makePixelBuffer()
        try await rig.capturer.startCapture()
        rig.processor.blocksNextFrame = true
        rig.captureWithoutWaiting(first)
        try rig.processor.waitUntilBlocked()
        try rig.captureWithoutWaiting(makePixelBuffer()) // pending behind `first`
        try await rig.capturer.stopCapture()
        rig.processor.release.signal()
        rig.drain()
        rig.idleTicks(3)

        #expect(rig.sink.buffers.map(ObjectIdentifier.init) == [ObjectIdentifier(first)])
    }

    @Test func aFrameCapturedAfterStopIsStillResent() async throws {
        let rig = Rig()
        let frame = try makePixelBuffer()
        try await rig.capturer.startCapture()
        try await rig.capturer.stopCapture()
        rig.capture(frame) // e.g. a buffer capturer's only frame, captured before it is started again
        rig.idleTicks(2)
        #expect(rig.sink.buffers.map(ObjectIdentifier.init) == [frame, frame].map(ObjectIdentifier.init))
    }

    @Test func withoutResendAFrameSkippedWhileBusyIsDropped() throws {
        let rig = Rig(repeatsLastFrameWhileIdle: false)
        let first = try makePixelBuffer()
        rig.processor.blocksNextFrame = true
        rig.captureWithoutWaiting(first)
        try rig.processor.waitUntilBlocked()
        try rig.captureWithoutWaiting(makePixelBuffer())
        rig.processor.release.signal()
        rig.drain()
        rig.idleTicks(3)
        #expect(rig.sink.buffers.count == 1) // camera tracks keep the old skip behaviour
        #expect(rig.sink.buffers.first === first)
    }
}

private final class Rig: @unchecked Sendable {
    let sink = FrameSink()
    let processor = HidingProcessor()
    let capturer: BufferCapturer

    init(repeatsLastFrameWhileIdle: Bool = true) {
        capturer = BufferCapturer(delegate: sink, options: BufferCaptureOptions(dimensions: .h720_169))
        capturer.set(repeatsLastFrameWhileIdle: repeatsLastFrameWhileIdle)
        capturer.processor = processor
    }

    func capture(_ buffer: CVPixelBuffer) {
        captureWithoutWaiting(buffer)
        drain()
    }

    func captureWithoutWaiting(_ buffer: CVPixelBuffer) {
        capturer.capture(buffer)
    }

    /// Fires the 1 s idle timer `count` times, waiting for each.
    func idleTicks(_ count: Int) {
        for _ in 0 ..< count {
            capturer.repeatLastFrameIfIdle()
            drain()
        }
    }

    /// Blocks `processingQueue` until the returned semaphore is signalled (or the ceiling passes).
    func holdProcessingQueue() -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        capturer.processingQueue.async { _ = gate.wait(timeout: .now() + HidingProcessor.waitCeiling) }
        return gate
    }

    func drain() {
        capturer.processingQueue.sync {}
    }
}

private final class FrameSink: NSObject, LKRTCVideoCapturerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _buffers: [CVPixelBuffer] = []
    var buffers: [CVPixelBuffer] { lock.withLock { _buffers } }

    func capturer(_: LKRTCVideoCapturer, didCapture frame: LKRTCVideoFrame) {
        guard let buffer = (frame.buffer as? LKRTCCVPixelBuffer)?.pixelBuffer else { return }
        lock.withLock { _buffers.append(buffer) }
    }
}

/// Drops every frame while `isHiding`; decides before it optionally blocks, like a filter whose state can change
/// while a frame is in flight.
private final class HidingProcessor: NSObject, VideoProcessor, @unchecked Sendable {
    static let waitCeiling: DispatchTimeInterval = .seconds(5)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _isHiding = false
    private var _blocksNextFrame = false
    private var _seen: [CVPixelBuffer] = []

    var isHiding: Bool {
        get { lock.withLock { _isHiding } }
        set { lock.withLock { _isHiding = newValue } }
    }

    var blocksNextFrame: Bool {
        get { lock.withLock { _blocksNextFrame } }
        set { lock.withLock { _blocksNextFrame = newValue } }
    }

    var seen: [CVPixelBuffer] { lock.withLock { _seen } }

    /// Waits until a blocking frame is inside `process`, failing rather than hanging if none arrives.
    func waitUntilBlocked() throws {
        let result = entered.wait(timeout: .now() + Self.waitCeiling)
        try #require(result == .success, "no frame reached the processor within the ceiling")
    }

    func process(frame: VideoFrame) -> VideoFrame? {
        let (accept, block) = lock.withLock {
            if let buffer = (frame.buffer as? CVPixelVideoBuffer)?.pixelBuffer { _seen.append(buffer) }
            defer { _blocksNextFrame = false }
            return (!_isHiding, _blocksNextFrame)
        }
        if block {
            entered.signal()
            // A missing release must not hang the suite: give up after the ceiling and let the test fail on
            // the order it then sees.
            _ = release.wait(timeout: .now() + Self.waitCeiling)
        }
        return accept ? frame : nil
    }
}

private func makePixelBuffer() throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
    CVPixelBufferCreate(kCFAllocatorDefault, 1280, 720, kCVPixelFormatType_32BGRA, attributes, &buffer)
    return try #require(buffer)
}
