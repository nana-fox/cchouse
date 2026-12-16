"""Local-only fixture. All targets are served by synthetic responses."""
import socketserver
import struct


def read_exact(reader, size):
    value = reader.read(size)
    if len(value) != size:
        raise EOFError
    return value


class Socks(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            if read_exact(self.rfile, 3) != b"\x05\x01\x00":
                return
            self.wfile.write(b"\x05\x00")
            data = read_exact(self.rfile, 10)
            if data[:4] != b"\x05\x01\x00\x01":
                return
            self.wfile.write(b"\x05\x00\x00\x01" + bytes(6))
            if data[4:] == b"\x08\x08\x08\x08\x00\x35":
                self.dns()
            elif data[4:] == b"\x01\x01\x01\x01" + struct.pack("!H", 38471):
                while block := self.rfile.read1(8192):
                    self.wfile.write(block)
        except (EOFError, OSError):
            return

    def dns(self):
        while True:
            length = struct.unpack("!H", read_exact(self.rfile, 2))[0]
            request = bytearray(read_exact(self.rfile, length))
            request[2] |= 0x80
            request[3] |= 0x80
            qtype = struct.unpack("!H", request[length - 4 : length - 2])[0]
            if qtype == 1:
                request[6:8] = struct.pack("!H", 1)
                request += b"\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\x08\x08\x04\x04"
            self.wfile.write(struct.pack("!H", len(request)) + request)


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True


with Server(("127.0.0.1", 0), Socks) as server:
    print(f"127.0.0.1:{server.server_address[1]}", flush=True)
    server.serve_forever()
