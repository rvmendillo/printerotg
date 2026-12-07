import os
import socket
import tempfile
import threading
import time
import unittest

import printotg_bridge as b


class MemorySink(b.Sink):
    def __init__(self, fail=False):
        self.jobs = []
        self.fail = fail

    def write_job(self, data):
        if self.fail:
            raise OSError("paper out")
        self.jobs.append(data)


def start(sink):
    done = threading.Event()
    server = b.JobServer(("127.0.0.1", 0), sink, on_job=lambda n: done.set())
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, done


def send(port, data):
    with socket.create_connection(("127.0.0.1", port)) as s:
        s.sendall(data)


class BridgeTests(unittest.TestCase):
    def test_forwards_job_byte_for_byte(self):
        sink = MemorySink()
        server, done = start(sink)
        try:
            job = bytes(range(256)) * 2000  # 512 KB, spans many recv() calls
            send(server.server_address[1], job)
            self.assertTrue(done.wait(5))
            self.assertEqual(sink.jobs, [job])
        finally:
            server.shutdown()
            server.server_close()

    def test_jobs_are_not_interleaved(self):
        sink = MemorySink()
        server, _ = start(sink)
        try:
            port = server.server_address[1]
            jobs = [bytes([i]) * 100_000 for i in range(5)]
            threads = [threading.Thread(target=send, args=(port, j)) for j in jobs]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            deadline = time.time() + 5
            while len(sink.jobs) < 5 and time.time() < deadline:
                time.sleep(0.02)
            self.assertEqual(sorted(sink.jobs), sorted(jobs))
        finally:
            server.shutdown()
            server.server_close()

    def test_empty_connection_prints_nothing(self):
        sink = MemorySink()
        server, _ = start(sink)
        try:
            send(server.server_address[1], b"")
            time.sleep(0.2)
            self.assertEqual(sink.jobs, [])
        finally:
            server.shutdown()
            server.server_close()

    def test_failure_keeps_server_running(self):
        sink = MemorySink(fail=True)
        server, _ = start(sink)
        try:
            send(server.server_address[1], b"x")
            time.sleep(0.2)
            sink.fail = False
            send(server.server_address[1], b"y")
            deadline = time.time() + 5
            while not sink.jobs and time.time() < deadline:
                time.sleep(0.02)
            self.assertEqual(sink.jobs, [b"y"])
        finally:
            server.shutdown()
            server.server_close()

    def test_device_file_sink(self):
        with tempfile.NamedTemporaryFile(delete=False) as f:
            path = f.name
        try:
            b.DeviceFileSink(path).write_job(b"\x1b@hello")
            with open(path, "rb") as f:
                self.assertEqual(f.read(), b"\x1b@hello")
        finally:
            os.unlink(path)

    def test_make_sink(self):
        self.assertIsInstance(b.make_sink("/dev/usb/lp0"), b.DeviceFileSink)
        s = b.make_sink("usb:04b8:0005")
        self.assertEqual((s.vendor, s.product), (0x04B8, 0x0005))
        self.assertIsInstance(b.make_sink("EPSON_LX_310"),
                              b.WindowsRawSink if b.platform.system() == "Windows" else b.CupsRawSink)


if __name__ == "__main__":
    unittest.main()
