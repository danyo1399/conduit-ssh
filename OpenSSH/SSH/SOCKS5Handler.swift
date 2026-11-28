import NIOCore

/// Minimal SOCKS5 server (RFC 1928): no authentication, CONNECT only, which is
/// what `ssh -D` offers. Once a CONNECT request is parsed, `openTunnel` creates
/// the SSH direct-tcpip channel and the two sides are glued together.
final class SOCKS5Handler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    /// Bytes received before the tunnel was ready are passed on to the glue handler.
    typealias InboundOut = ByteBuffer
    typealias OutboundOut = ByteBuffer

    /// Opens a channel to host:port through SSH, adding `glue` to its pipeline.
    typealias TunnelOpener = (_ host: String, _ port: Int, _ glue: GlueHandler) async throws -> Void

    private enum State {
        case greeting, request, connecting, done
    }

    private enum Reply: UInt8 {
        case succeeded = 0x00
        case generalFailure = 0x01
        case hostUnreachable = 0x04
        case commandNotSupported = 0x07
        case addressTypeNotSupported = 0x08
    }

    private var state: State = .greeting
    private var buffer = ByteBuffer()
    private let openTunnel: TunnelOpener

    init(openTunnel: @escaping TunnelOpener) {
        self.openTunnel = openTunnel
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        process(context: context)
    }

    private func process(context: ChannelHandlerContext) {
        switch state {
        case .greeting:
            // VER, NMETHODS, METHODS...
            guard buffer.readableBytes >= 2,
                  let version = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let count = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self) else { return }
            guard version == 5 else {
                context.close(promise: nil)
                return
            }
            guard buffer.readableBytes >= 2 + Int(count) else { return }
            buffer.moveReaderIndex(forwardBy: 2)
            let methods = buffer.readBytes(length: Int(count)) ?? []
            if methods.contains(0x00) {
                write(context: context, bytes: [0x05, 0x00])
                state = .request
                process(context: context)
            } else {
                write(context: context, bytes: [0x05, 0xFF])
                context.close(promise: nil)
            }

        case .request:
            switch parseRequest() {
            case .incomplete:
                return
            case .failure(let reply):
                sendReply(context: context, reply)
                context.close(promise: nil)
            case .connect(let host, let port):
                state = .connecting
                startTunnel(context: context, host: host, port: port)
            }

        case .connecting, .done:
            // Bytes sent before the tunnel is up stay in `buffer` and are forwarded later.
            break
        }
    }

    private enum ParsedRequest {
        case incomplete
        case failure(Reply)
        case connect(host: String, port: Int)
    }

    private func parseRequest() -> ParsedRequest {
        // VER, CMD, RSV, ATYP, DST.ADDR, DST.PORT
        guard buffer.readableBytes >= 5 else { return .incomplete }
        let start = buffer.readerIndex
        guard let version = buffer.getInteger(at: start, as: UInt8.self),
              let command = buffer.getInteger(at: start + 1, as: UInt8.self),
              let addressType = buffer.getInteger(at: start + 3, as: UInt8.self) else { return .incomplete }
        guard version == 5 else { return .failure(.generalFailure) }

        let addressLength: Int
        switch addressType {
        case 0x01: addressLength = 4
        case 0x04: addressLength = 16
        case 0x03:
            guard let length = buffer.getInteger(at: start + 4, as: UInt8.self) else { return .incomplete }
            addressLength = 1 + Int(length)
        default:
            return .failure(.addressTypeNotSupported)
        }
        let total = 4 + addressLength + 2
        guard buffer.readableBytes >= total else { return .incomplete }

        guard command == 0x01 else {
            buffer.moveReaderIndex(forwardBy: total)
            return .failure(.commandNotSupported)
        }

        buffer.moveReaderIndex(forwardBy: 4)
        let host: String
        switch addressType {
        case 0x01:
            let bytes = buffer.readBytes(length: 4) ?? []
            host = bytes.map(String.init).joined(separator: ".")
        case 0x04:
            let bytes = buffer.readBytes(length: 16) ?? []
            host = stride(from: 0, to: 16, by: 2)
                .map { String(format: "%x", (UInt16(bytes[$0]) << 8) | UInt16(bytes[$0 + 1])) }
                .joined(separator: ":")
        default:
            let length = Int(buffer.readInteger(as: UInt8.self) ?? 0)
            host = buffer.readString(length: length) ?? ""
        }
        let port = Int(buffer.readInteger(as: UInt16.self) ?? 0)
        return .connect(host: host, port: port)
    }

    private func startTunnel(context: ChannelHandlerContext, host: String, port: Int) {
        // Stop reading until the tunnel is ready.
        _ = context.channel.setOption(ChannelOptions.autoRead, value: false)

        let (localGlue, sshGlue) = GlueHandler.matchedPair()
        let promise = context.eventLoop.makePromise(of: Void.self)
        let openTunnel = self.openTunnel
        promise.completeWithTask {
            try await openTunnel(host, port, sshGlue)
        }

        promise.futureResult.whenComplete { [self] result in
            guard context.channel.isActive else { return }
            switch result {
            case .success:
                self.state = .done
                self.sendReply(context: context, .succeeded)
                let leftover = self.buffer
                self.buffer = ByteBuffer()
                do {
                    // We are on the channel's event loop here.
                    try context.pipeline.syncOperations.addHandler(localGlue, position: .after(self))
                } catch {
                    context.close(promise: nil)
                    return
                }
                if leftover.readableBytes > 0 {
                    context.fireChannelRead(self.wrapInboundOut(leftover))
                    context.fireChannelReadComplete()
                }
                context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
                _ = context.channel.setOption(ChannelOptions.autoRead, value: true)
            case .failure:
                self.sendReply(context: context, .hostUnreachable)
                context.close(promise: nil)
            }
        }
    }

    private func sendReply(context: ChannelHandlerContext, _ reply: Reply) {
        // BND.ADDR 0.0.0.0, BND.PORT 0.
        write(context: context, bytes: [0x05, reply.rawValue, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    }

    private func write(context: ChannelHandlerContext, bytes: [UInt8]) {
        var out = context.channel.allocator.buffer(capacity: bytes.count)
        out.writeBytes(bytes)
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
    }
}
