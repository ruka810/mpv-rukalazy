"""Run offline VapourSynth exports with a binary stdout -> stdin pipe."""

import argparse
from fractions import Fraction
import json
import math
import pathlib
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from _win_process_guard import ProcessTreeJob, start_parent_watchdog

EXIT_VS_BYPASSED = 42
MAX_REASONABLE_FPS = 240.0


class VsBypassedError(RuntimeError):
    """Raised when a VapourSynth script intentionally aborts for unsupported input."""


def checked(args, **kwargs):
    result = subprocess.run(args, capture_output=True, text=True, encoding="utf-8", errors="replace", **kwargs)
    if result.returncode:
        raise RuntimeError(f"{args[0]} exited with {result.returncode}:\n{result.stderr}\n{result.stdout}")
    return result.stdout


def _parse_rate(rate):
    if not rate or "/" not in rate:
        return None
    try:
        num, den = map(int, rate.split("/", 1))
    except ValueError:
        return None
    if num <= 0 or den <= 0:
        return None
    return num, den


def resolve_source_fps(source_info, fallback_fps=None):
    candidates = []
    for key in ("avg_frame_rate", "r_frame_rate"):
        parsed = _parse_rate(source_info.get(key))
        if parsed:
            num, den = parsed
            if num / den <= MAX_REASONABLE_FPS:
                return num, den
            candidates.append(parsed)
    if isinstance(fallback_fps, (int, float)) and math.isfinite(fallback_fps) and 0 < fallback_fps <= MAX_REASONABLE_FPS:
        frac = Fraction(fallback_fps).limit_denominator(100000)
        if frac.numerator > 0 and frac.denominator > 0:
            return frac.numerator, frac.denominator
    if candidates:
        return candidates[0]
    raise RuntimeError(f"Invalid source frame rate: {source_info}")


def extract_vs_bypass_reason(text):
    if not text or "已临时中止" not in text:
        return None
    for line in text.splitlines():
        stripped = line.strip()
        if "已临时中止" in stripped:
            stripped = re.sub(r"^(?:Python\s+exception|Exception)\s*:\s*", "", stripped)
            return stripped
    return "VapourSynth 滤镜已临时中止。"


def write_status(status_file, payload):
    if not status_file:
        return
    try:
        path = pathlib.Path(status_file)
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        tmp.replace(path)
    except Exception:
        pass


def export(job):
    status_file = job.get("status_file")
    write_status(status_file, {"stage": "init", "detail": "正在读取视频信息与初始化 VapourSynth…"})
    source_info = json.loads(checked([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
        "stream=avg_frame_rate,r_frame_rate", "-of", "json", job["source"],
    ]))["streams"][0]
    num, den = resolve_source_fps(source_info, job.get("container_fps"))

    original = pathlib.Path(job["script"]).resolve()
    # Define mpv's injected globals instead of rewriting a particular assignment.
    header = (
        "import vapoursynth as _capture_vs\n"
        "import sys as _capture_sys\n"
        f"_capture_sys.path.insert(0, {str(original.parent)!r})\n"
        f"container_fps = {num} / {den}\n"
        f"video_in = _capture_vs.core.bs.VideoSource({job['source']!r}, fpsnum={num}, fpsden={den})\n"
    )
    with tempfile.TemporaryDirectory(prefix="mpv-capture-") as temp:
        offline = pathlib.Path(temp) / "offline.vpy"
        offline.write_text(header + original.read_text(encoding="utf-8-sig"), encoding="utf-8")
        write_status(status_file, {"stage": "init", "detail": "正在加载 VapourSynth 脚本 / 编译模型引擎…"})
        # Keep relative model/import paths relative to the original script.
        try:
            info = checked([job["vspipe"], "--info", str(offline)], cwd=original.parent)
        except RuntimeError as error:
            reason = extract_vs_bypass_reason(str(error))
            if reason:
                raise VsBypassedError(reason) from error
            raise
        fps = re.search(r"FPS:\s*(\d+)\s*/\s*(\d+)", info)
        frames = re.search(r"Frames:\s*(\d+)", info)
        if not fps or not frames:
            raise RuntimeError(f"Cannot read VSPipe output frame count/rate:\n{info}")
        fps_num, fps_den = map(int, fps.groups())
        start = math.floor(job["start"] * fps_num / fps_den)
        # VSPipe --end is inclusive. Never request past the last output frame.
        end = min(int(frames[1]), math.ceil((job["start"] + job["duration"]) * fps_num / fps_den)) - 1
        if start > end:
            raise RuntimeError("The selected range contains no output frames")
        total_frames = end - start + 1
        write_status(status_file, {
            "stage": "render",
            "total_frames": total_frames,
            "fps": fps_num / fps_den,
            "detail": "正在离线渲染（等待首帧输出…）",
        })
        vs_args = [job["vspipe"], "-c", "y4m", "--start", str(start), "--end", str(end), str(offline), "-"]
        creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        with ProcessTreeJob() as proc_job, tempfile.TemporaryFile() as errors:
            producer = subprocess.Popen(
                vs_args, stdout=subprocess.PIPE, stderr=errors, cwd=original.parent,
                creationflags=creationflags,
            )
            proc_job.assign_popen(producer)
            try:
                consumer = subprocess.Popen(
                    job["ffmpeg_args"], stdin=producer.stdout, stdout=subprocess.DEVNULL,
                    stderr=subprocess.PIPE, creationflags=creationflags,
                )
                proc_job.assign_popen(consumer)
                producer.stdout.close()
                try:
                    _, ff_errors = consumer.communicate()
                finally:
                    if consumer.poll() is None:
                        consumer.kill()
                        consumer.wait()
                if consumer.returncode and producer.poll() is None:
                    producer.terminate()
                vs_status = producer.wait()
            finally:
                producer.stdout.close()
                if producer.poll() is None:
                    producer.kill()
                    producer.wait()
            errors.seek(0)
            vs_errors = errors.read().decode("utf-8", errors="replace")
            if consumer.returncode or vs_status:
                raise RuntimeError(
                    f"FFmpeg exited with {consumer.returncode}:\n{ff_errors.decode('utf-8', errors='replace')}\n"
                    f"VSPipe exited with {vs_status}:\n{vs_errors}"
                )


if __name__ == "__main__":
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    parser = argparse.ArgumentParser()
    parser.add_argument("job_path")
    parser.add_argument("--ppid", type=int, default=0)
    cli_args = parser.parse_args()
    if cli_args.ppid > 0:
        start_parent_watchdog(cli_args.ppid)
    try:
        export(json.loads(pathlib.Path(cli_args.job_path).read_text(encoding="utf-8")))
    except VsBypassedError as error:
        print(error, file=sys.stderr)
        sys.exit(EXIT_VS_BYPASSED)
    except Exception as error:
        print(error, file=sys.stderr)
        sys.exit(1)
