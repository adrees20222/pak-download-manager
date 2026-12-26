"""Run a real debug-engine >4 GiB transfer against the loopback fixture."""
import ctypes, tempfile, hashlib, shutil, json, time
from pathlib import Path
from soak_test import resolve_ffi_lib, sha256_file

def main():
    size = 2**32 + 100 * 1024**2
    block = (b'PAKDM_TEST_BLOCK_' * 4096)[:65536]
    expected = hashlib.sha256()
    for _ in range(size // len(block)):
        expected.update(block)
    lib = ctypes.CDLL(str(resolve_ffi_lib()))
    lib.pak_start_download.restype = ctypes.c_uint64
    lib.pak_start_download.argtypes = [ctypes.c_char_p]
    lib.pak_poll_events.restype = ctypes.c_void_p
    lib.pak_free_string.argtypes = [ctypes.c_void_p]
    lib.pak_free_string.restype = None
    with tempfile.TemporaryDirectory(dir='build', prefix='large-debug-') as tmp:
        if shutil.disk_usage(tmp).free < size * 2:
            raise RuntimeError('Insufficient space for fixture')
        start=time.monotonic()
        ident=lib.pak_start_download(json.dumps(dict(
            url='http://127.0.0.1:18923/stream/4gb.bin',save_dir=str(Path(tmp).resolve()),
            filename='large.bin',max_connections=32)).encode())
        assert ident
        while time.monotonic()-start < 600:
            time.sleep(.1)
            p=lib.pak_poll_events()
            if not p: continue
            try: events=json.loads(ctypes.string_at(p))
            finally: lib.pak_free_string(p)
            for ev in events:
                if ev['id']!=ident or ev['type']=='progress':continue
                assert ev['type']=='completed',ev
                output=Path(tmp)/'large.bin'
                assert output.stat().st_size==size
                assert sha256_file(output)==expected.hexdigest()
                print('PASS',size,expected.hexdigest(),round(time.monotonic()-start,2))
                return
        raise TimeoutError('Native engine timed out')

if __name__=='__main__': main()
