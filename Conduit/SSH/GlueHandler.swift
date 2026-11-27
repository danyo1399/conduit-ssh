import NIOCore

/// Joins two channels so bytes read from one are written to the other, with
/// half-close and backpressure propagation. Both channels must share an event loop.
///
/// Based on the GlueHandler pattern from the SwiftNIO examples (Apache 2.0), with
/// one addition: writes and closes that arrive before the partner handler is added
/// are buffered, so no data is lost while the second channel is still being set up.
final class GlueHandler {
    private var partner: GlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    // State received from the partner before our handler was added.
    private var bufferedWrites: [NIOAny] = []
    private var bufferedFlush = false
    private var bufferedOutputClose = false
    private var bufferedFullClose = false

    private init() {}

    static func matchedPair() -> (GlueHandler, GlueHandler) {
        let first = GlueHandler()
        let second = GlueHandler()
        first.partner = second
        second.partner = first
        return (first, second)
    }

    // MARK: Calls made by the partner

    private func partnerWrite(_ data: NIOAny) {
        guard let context else {
            bufferedWrites.append(data)
            return
        }
        context.write(data, promise: nil)
    }

    private func partnerFlush() {
        guard let context else {
            bufferedFlush = true
            return
        }
        context.flush()
    }

    private func partnerWriteEOF() {
        guard let context else {
            bufferedOutputClose = true
            return
        }
        context.close(mode: .output, promise: nil)
    }

    private func partnerCloseFull() {
        guard let context else {
            bufferedFullClose = true
            return
        }
        context.close(promise: nil)
    }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    private var partnerWritable: Bool {
        context?.channel.isWritable ?? false
    }
}

extension GlueHandler: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context

        if !bufferedWrites.isEmpty {
            for data in bufferedWrites {
                context.write(data, promise: nil)
            }
            bufferedWrites.removeAll()
            context.flush()
        } else if bufferedFlush {
            context.flush()
        }
        bufferedFlush = false

        if bufferedFullClose {
            context.close(promise: nil)
        } else if bufferedOutputClose {
            context.close(mode: .output, promise: nil)
        }

        // The partner may have deferred a read while we were missing.
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        self.partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        partner?.partnerWrite(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.partnerCloseFull()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            partner?.partnerWriteEOF()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.partnerCloseFull()
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
