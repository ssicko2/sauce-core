"""Benchmark the iOS HTDemucs CPU settings on Windows.

Usage: python scripts/benchmark-stems.py path/to/htdemucs_fp16weights.onnx [--compare]
Use --compare for the build 6 baseline and build 7 high-headroom profile only.
Requires Python 3.11+, numpy and onnxruntime==1.24.2. No network access.
One process per profile keeps the Windows peak working set independent.
Durations are in ms, peaks in MiB, max_delta in normalized sample units.
"""
import ctypes as ct
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


class Counters(ct.Structure):
    _fields_ = [('size', ct.c_uint32), ('faults', ct.c_uint32)] + [
        (s, ct.c_size_t) for s in 'peak working p1 p2 np1 np2 page pagepeak'.split()
    ]


def peak_mb():
    p = Counters()
    p.size = ct.sizeof(p)
    if not ct.windll.psapi.GetProcessMemoryInfo(ct.c_void_p(-1), ct.byref(p), p.size):
        raise ct.WinError()
    return round(p.peak / 1048576, 2)


def measure(model, directory, opt, prepack, threads, shrink):
    import numpy as np
    import onnxruntime as rt

    if rt.__version__ != '1.24.2':
        raise RuntimeError('Expected ONNX Runtime 1.24.2')
    options = rt.SessionOptions()
    options.intra_op_num_threads = int(threads)
    options.graph_optimization_level = {
        'basic': rt.GraphOptimizationLevel.ORT_ENABLE_BASIC,
        'extended': rt.GraphOptimizationLevel.ORT_ENABLE_EXTENDED,
    }[opt]
    options.add_session_config_entry('optimization.disable_specified_optimizers', 'ConstantFolding')
    options.add_session_config_entry('session.disable_prepacking', '0' if prepack == '1' else '1')
    options.add_session_config_entry('session.use_env_allocators', '0')
    start = time.perf_counter()
    session = rt.InferenceSession(model, options, providers=['CPUExecutionProvider'])
    init_ms = round(1000 * (time.perf_counter() - start), 2)
    init_peak = peak_mb()
    release = None
    if shrink == '1':
        release = rt.RunOptions()
        release.add_run_config_entry('memory.enable_memory_arena_shrinkage', 'cpu:0')
    times = []
    peak = []
    max_delta = 0.0
    rng = np.random.default_rng(42)
    for i in range(3):
        t = (np.arange(343980) + 257985 * i) / 44100
        pulse = np.exp(-15 * (t % .46))
        x = np.empty((1, 2, t.size), dtype=np.float32)
        for ch in range(2):
            x[0, ch] = (.23 * np.sin(2*np.pi*(165*t + (6+ch)*t*t))
                        + .31 * pulse * np.cos(2*np.pi*73*t)
                        + .04 * rng.normal(size=t.size) * pulse)
        start = time.perf_counter()
        y = session.run(['stems'], {'mix': x}, release if i == 0 else None)[0]
        times.append(round((time.perf_counter() - start) * 1000, 3))
        peak.append(peak_mb())
        if y.shape != (1, 4, 2, 343980) or y.dtype != np.float32:
            raise ValueError('Invalid output dimensions or element type')
        if not np.isfinite(y).all() or np.max(np.abs(y)) <= .01:
            raise ValueError('Invalid or silent output')
        ref = Path(directory) / f'{i}.bin'
        if (opt, prepack, threads, shrink) == ('basic', '0', '2', '0'):
            y.tofile(ref)
        # Compare small blocks so the comparison does not retain extra full tensors.
        with ref.open('rb') as f:
            a = y.ravel()
            for j in range(0, a.size, 65536):
                block = a[j:j+65536]
                delta = block - np.fromfile(f, np.float32, count=block.size)
                max_delta = max(max_delta, float(np.max(np.abs(delta))))
        # Drop all views of the output before requesting the next window.
        del block, a, y, x
    print(json.dumps(dict(shrink=int(shrink), opt=opt, pack=int(prepack), threads=int(threads), init=init_ms,
                          init_peak=init_peak, times=times, mean=round(sum(times)/3, 3),
                          peaks=peak, peak=peak_mb(), max_delta=max_delta)), flush=True)


def profiles(compare):
    if compare:
        yield 'basic', 0, 2, 0
        yield 'extended', 1, 5, 1
        return
    for threads in (2, 5, 4, 3):
        for opt, pack in [('basic', 0), ('basic', 1), ('extended', 1), ('extended', 0)]:
            yield opt, pack, threads, 0
    for opt, pack, threads in [
        ('extended', 1, 5), ('basic', 1, 5), ('extended', 0, 5),
        ('basic', 0, 5), ('extended', 1, 3), ('basic', 0, 2),
        ('extended', 0, 3), ('extended', 1, 4)
    ]:
        yield opt, pack, threads, 1


if __name__ == '__main__':
    if len(sys.argv) == 7:
        measure(*sys.argv[1:])
    elif sys.platform == 'win32' and len(sys.argv) >= 2 and sys.argv[2:] in ([], ['--compare']):
        model = Path(sys.argv[1])
        with model.open('rb') as f:
            if hashlib.file_digest(f, 'sha256').hexdigest() != 'd05c269d0178d2a72ad484b10b11dd370193fc923201c3b27a99f848745db70a':
                raise ValueError('HTDemucs model digest mismatch')
        os.environ['OPENBLAS_NUM_THREADS'] = '1'
        with tempfile.TemporaryDirectory() as directory:
            for opt, pack, threads, shrink in profiles('--compare' in sys.argv[2:]):
                subprocess.run([sys.executable, __file__, str(model), directory,
                                opt, str(pack), str(threads), str(shrink)], check=True)
    else:
        sys.exit(__doc__)
