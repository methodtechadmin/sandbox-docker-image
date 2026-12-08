from fastapi import FastAPI, HTTPException, Request, Body
from fastapi.responses import JSONResponse
import os
import fcntl
import logging
import subprocess
import tempfile
import threading
import uuid
import json
import urllib.request
import urllib.error

app = FastAPI()
logger = logging.getLogger("sandbox.internal_api")
if not logger.handlers:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

BUCKET = os.environ.get("S3_BUCKET")
USER_ID = os.environ.get("USER_ID")
SESSION_ID = os.environ.get("SESSION_ID")
WORKSPACE_PATH = "/workspace"
LOCAL_SHARE_ROOT = "/home/coder/.local/share"
CODE_SERVER_ROOT = os.path.join(LOCAL_SHARE_ROOT, "code-server")
EXTENSIONS_DIR = os.path.join(CODE_SERVER_ROOT, "extensions")
# The API that started this sandbox (staging or production), passed in by that API.
SANDBOX_API_BASE = (os.environ.get("SANDBOX_API_BASE") or "https://api.methodtech.in").rstrip("/")
UPDATE_STATUS_URL = f"{SANDBOX_API_BASE}/api/v1/sandbox/update-status-from-container/"
# Shared with start.sh. Must stay outside /tmp so the coder user cannot hold it.
ARCHIVE_LOCK_PATH = "/run/sandbox-archive.flock"
# Written by start.sh only after a confirmed S3 restore; --delete is unsafe without it.
RESTORE_OK_MARKER = "/run/sandbox-restore.ok"
# This container's ECS task ARN, written by start.sh.
TASK_ARN_FILE = "/run/sandbox-task-arn"


def _own_task_arn() -> str:
    try:
        with open(TASK_ARN_FILE) as f:
            return f.read().strip()
    except OSError:
        return ""


def _is_current_task() -> bool:
    """
    False only when s3://<bucket>/<user>/.active-task names a different (newer) container.
    Unknown states (no ARN, S3 read error, no marker yet) count as current.
    """
    own = _own_task_arn()
    if not own or not BUCKET or not USER_ID:
        return True
    result = subprocess.run(
        ["aws", "s3", "cp", f"s3://{BUCKET}/{USER_ID}/.active-task", "-"],
        capture_output=True,
        text=True,
    )
    active = result.stdout.strip() if result.returncode == 0 else ""
    if active and active != own:
        logger.warning("Superseded by newer container %s; this container %s must not save", active, own)
        return False
    return True

# In-memory job store: job_id -> {done, success, error, result}
_jobs: dict = {}


@app.on_event("startup")
def _log_api_startup():
    logger.info(
        "internal_api startup: pid=%s nodename=%s ecs_v4_meta=%s",
        os.getpid(),
        os.uname().nodename,
        "yes" if os.environ.get("ECS_CONTAINER_METADATA_URI_V4") else "no",
    )


@app.on_event("shutdown")
def _log_api_shutdown():
    logger.info("internal_api shutdown (uvicorn stopping)")


@app.get("/")
def health():
    return {
        "status": "archive-api-running",
        "bucket": BUCKET,
        "user_id": USER_ID,
    }


def _extension_folder_names():
    """Installed extension directories, excluding Copilot."""
    if not os.path.isdir(EXTENSIONS_DIR):
        return []
    names = []
    for name in os.listdir(EXTENSIONS_DIR):
        if name.startswith("GitHub.copilot") or name.startswith("github.copilot"):
            continue
        if os.path.isdir(os.path.join(EXTENSIONS_DIR, name)):
            names.append(name)
    return sorted(names)


def _upload_verified_tarball(tar_args, dest):
    """Build a tarball in a private temp file, check it reads back completely, then upload."""
    fd, tar_path = tempfile.mkstemp(prefix="sandbox-archive-", suffix=".tar.gz", dir="/tmp")
    os.close(fd)
    try:
        subprocess.run(["tar", "czf", tar_path, *tar_args], check=True)
        verify = subprocess.run(
            ["tar", "tzf", tar_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        if verify.returncode != 0:
            raise RuntimeError(
                f"tarball failed verification, not uploading: {verify.stderr.strip()}"
            )
        subprocess.run(
            ["aws", "s3", "cp", tar_path, dest, "--only-show-errors"],
            check=True,
        )
    finally:
        try:
            os.remove(tar_path)
        except FileNotFoundError:
            pass


def _archive_extensions():
    """Upload every installed extension. Refuse to replace S3 with an empty archive."""
    names = _extension_folder_names()
    logger.info(
        "Extension folders to archive: %s",
        " ".join(names) if names else "<none>",
    )
    if not names:
        raise RuntimeError(
            "no extension folders on disk; refusing to replace the S3 extensions archive"
        )

    dest = f"s3://{BUCKET}/{USER_ID}/vscode-extensions.tar.gz"
    _upload_verified_tarball(
        [
            "--exclude=GitHub.copilot*",
            "--exclude=github.copilot*",
            "-C", EXTENSIONS_DIR,
            ".",
        ],
        dest,
    )
    logger.info("VS Code extensions tarball uploaded to %s (%s)", dest, " ".join(names))
    return names


def _archive_user_data():
    """Upload code-server profile state. The extensions directory is archived separately."""
    if not os.path.isdir(CODE_SERVER_ROOT):
        raise RuntimeError(f"code-server user data directory missing: {CODE_SERVER_ROOT}")

    dest = f"s3://{BUCKET}/{USER_ID}/vscode-user-data.tar.gz"
    _upload_verified_tarball(
        [
            "--exclude=code-server/extensions",
            "--exclude=code-server/extensions/*",
            "-C", LOCAL_SHARE_ROOT,
            "code-server",
        ],
        dest,
    )
    logger.info("VS Code user data tarball uploaded to %s", dest)
    return dest


def _archive_workspace_files(submit_type: str):
    folders = ["scratch"]
    if submit_type != "scratch":
        folders.append(submit_type)

    sync_excludes = ["__pycache__/*", ".git/*", ".pytest_cache/*", ".venv/*", "venv/*"]
    allow_delete = os.path.exists(RESTORE_OK_MARKER)
    if not allow_delete:
        logger.warning("Workspace restore not confirmed; uploading without --delete")
    for folder in folders:
        sync_cmd = [
            "aws", "s3", "sync",
            f"{WORKSPACE_PATH}/",
            f"s3://{BUCKET}/{USER_ID}/{folder}/",
            "--only-show-errors",
        ]
        if allow_delete:
            sync_cmd.append("--delete")
        for pattern in sync_excludes:
            sync_cmd.extend(["--exclude", pattern])
        subprocess.run(sync_cmd, check=True)

    return sum(1 for _root, _dirs, files in os.walk(WORKSPACE_PATH) for _file in files)


def _do_archive(job_id: str, submit_type: str, caller: str):
    """Run one archive at a time; overlapping jobs used to corrupt each other's tarballs."""
    try:
        lock_file = open(ARCHIVE_LOCK_PATH, "a")
    except OSError as e:
        logger.error("Archive lock unavailable (%s); archiving without it", e)
        _run_archive(job_id, submit_type, caller)
        return
    with lock_file:
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            logger.info("Archive job %s waiting for the running archive to finish", job_id)
            fcntl.flock(lock_file, fcntl.LOCK_EX)
        try:
            _run_archive(job_id, submit_type, caller)
        finally:
            fcntl.flock(lock_file, fcntl.LOCK_UN)


def _run_archive(job_id: str, submit_type: str, caller: str):
    """Upload extensions, editor state, and workspace. All three must succeed."""
    errors = []
    extension_names = []
    local_file_count = 0
    try:
        if not BUCKET:
            raise RuntimeError("S3_BUCKET not configured")
        if not USER_ID:
            raise RuntimeError("USER_ID missing")

        if not _is_current_task():
            _jobs[job_id] = {
                "done": True,
                "success": True,
                "error": None,
                "result": {"status": "skipped-superseded", "files_uploaded": 0, "extensions": []},
            }
            return

        # Extensions first. The workspace sync is the slow step, and a kill
        # during that sync must not leave newly installed extensions unsaved.
        try:
            extension_names = _archive_extensions()
        except Exception as e:
            logger.exception("Extension archive failed: %s", e)
            errors.append(f"extensions: {e}")

        try:
            _archive_user_data()
        except Exception as e:
            logger.exception("User data archive failed: %s", e)
            errors.append(f"user-data: {e}")

        try:
            local_file_count = _archive_workspace_files(submit_type)
            logger.info(
                "API archive sync complete: caller=%s local_files=%s bucket=%s",
                caller, local_file_count, BUCKET,
            )
        except Exception as e:
            logger.exception("Workspace archive failed: %s", e)
            errors.append(f"workspace: {e}")

        if errors:
            raise RuntimeError("; ".join(errors))

        scratch_path = f"{USER_ID}/scratch"
        submit_type_path = f"{USER_ID}/{submit_type}" if submit_type != "scratch" else None
        _jobs[job_id] = {
            "done": True,
            "success": True,
            "error": None,
            "result": {
                "status": "uploaded",
                "scratch_path": scratch_path,
                "submit_type_path": submit_type_path,
                "files_uploaded": local_file_count,
                "extensions": extension_names,
            },
        }
    except Exception as e:
        logger.exception("Archive job %s failed: %s", job_id, e)
        _jobs[job_id] = {
            "done": True,
            "success": False,
            "error": str(e),
            "result": {"extensions": extension_names, "files_uploaded": local_file_count},
        }


@app.post("/archive")
def archive_workspace(payload: dict = Body(...), request: Request = None):
    client_ip = request.client.host if request.client else "unknown"
    forwarded_for = request.headers.get("x-forwarded-for", "")
    user_agent = request.headers.get("user-agent", "")
    caller = forwarded_for.split(",")[0].strip() if forwarded_for else client_ip
    submit_type = payload.get("submit_type", "scratch")

    logger.info(
        "API archive request received: caller=%s client_ip=%s submit_type=%s user_agent=%s",
        caller, client_ip, submit_type, user_agent,
    )

    job_id = str(uuid.uuid4())
    _jobs[job_id] = {"done": False, "success": False, "error": None, "result": {}}

    t = threading.Thread(target=_do_archive, args=(job_id, submit_type, caller), daemon=False)
    t.start()

    return JSONResponse({"job_id": job_id}, status_code=202)


@app.get("/archive/status/{job_id}")
def archive_status(job_id: str):
    job = _jobs.get(job_id)
    if not job:
        raise HTTPException(status_code=404, detail="job not found")
    return job


@app.post("/update-status-from-container")
def update_status_from_container(request: Request = None):
    """
    Forward update-status callback payload to MethodTech API using env values.
    """
    client_ip = request.client.host if request and request.client else "unknown"
    if not USER_ID or not SESSION_ID:
        return JSONResponse(
            {"detail": "USER_ID and SESSION_ID are required in environment."},
            status_code=400,
        )

    payload = {"USER_ID": USER_ID, "SESSION_ID": SESSION_ID}
    task_arn = _own_task_arn()
    if task_arn:
        payload["TASK_ARN"] = task_arn
    logger.info(
        "Forwarding update-status callback: client_ip=%s user_id_set=%s session_id_set=%s task_arn=%s",
        client_ip,
        bool(USER_ID),
        bool(SESSION_ID),
        task_arn or "<unknown>",
    )

    raw_data = json.dumps(payload).encode("utf-8")
    outbound_request = urllib.request.Request(
        UPDATE_STATUS_URL,
        data=raw_data,
        headers={"Content-Type": "application/json"},
        method="POST",
    )

    try:
        with urllib.request.urlopen(outbound_request, timeout=15) as response:
            response_text = response.read().decode("utf-8") if response else ""
            parsed = json.loads(response_text) if response_text else {}
            return JSONResponse(parsed, status_code=response.status)
    except urllib.error.HTTPError as e:
        error_body = e.read().decode("utf-8") if e.fp else ""
        try:
            parsed_error = json.loads(error_body) if error_body else {}
        except json.JSONDecodeError:
            parsed_error = {"detail": error_body or "Upstream HTTP error"}
        return JSONResponse(parsed_error, status_code=e.code)
    except (urllib.error.URLError, TimeoutError) as e:
        logger.error("Failed forwarding update-status callback: %s", e)
        return JSONResponse(
            {"detail": "Failed to reach upstream update-status service."},
            status_code=502,
        )
