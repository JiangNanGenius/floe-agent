import os, select, stat, time

BOUND = 1048576
IDLE = 90
MAX_SECONDS = 3 * 3600
def require(ok):
    if not ok:
        raise ValueError("transfer boundary")


class Pipe:
    def __init__(self, incoming, outgoing, check=None):
        self.check = check
        self.next_check = 0
        self.rx, self.tx = incoming, outgoing
        self.deadline = time.monotonic() + MAX_SECONDS
        for fd in (incoming, outgoing):
            mode = os.fstat(fd).st_mode
            require(not os.isatty(fd) and (stat.S_ISFIFO(mode) or stat.S_ISSOCK(mode)))
            os.set_blocking(fd, False)

    def move(self, size, source=None, eof=False):
        require(0 < size <= BOUND)
        reading = source is None
        fd = self.rx if reading else self.tx
        dest = bytearray(size) if reading else source
        buf = memoryview(dest)
        end = time.monotonic() + IDLE
        while buf:
            if self.check and time.monotonic() >= self.next_check:
                self.check()
                self.next_check = time.monotonic() + 2
            timeout = min(end, self.deadline) - time.monotonic()
            if timeout <= 0:
                raise TimeoutError()
            a, b, _ = select.select([fd] if reading else [], [] if reading else [fd], [], min(timeout, 2))
            if not (a or b):
                continue
            try:
                if reading:
                    raw = os.read(fd, min(65536, len(buf)))
                    if eof:
                        require(not raw)
                        return
                    if not raw:
                        raise EOFError()
                    n = len(raw)
                    buf[:n] = raw
                else:
                    n = os.write(fd, buf[:65536])
                    require(n)
            except BlockingIOError:
                continue
            buf = buf[n:]
            end = time.monotonic() + IDLE
        return dest

    def write(self, data):
        self.move(len(data), data)

    def read(self, size):
        return self.move(size)

    def seal(self):
        require(self.tx >= 0)
        tx, self.tx = self.tx, -1
        os.close(tx)

    def eof(self):
        self.move(1, eof=True)
