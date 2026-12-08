export PYTHONWARNINGS=ignore
export REPO_ROOT="$(pwd)"

# EFS Python base directory (a virtualenv built from Python 3.10.12, home = /usr/bin)
EFS_PYTHON_BASE=/efs/auto/dev_ops/python/release_20231208.1.0.0

# The EFS venv's bin/python3.10 links to /usr/bin/python3. The Dockerfile points
# /usr/bin/python3 at the container's Python 3.10, so the EFS venv runs here.
export PYTHONPATH="${EFS_PYTHON_BASE}/lib/python3.10/site-packages${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONPATH=$PYTHONPATH:/efs/auto/dev_ops/mtech_library
export PYTHONPATH=$PYTHONPATH:/workspace

# Internal Python: start.sh and the archive API (uvicorn) use this. Always in the image.
export SANDBOX_PYTHON=/usr/local/bin/python3.10

# User Python: the EFS venv, for running files in the editor and terminal.
export PYTHON_CMD=${EFS_PYTHON_BASE}/bin/python3.10
export black=${EFS_PYTHON_BASE}/bin/black
export MOSEKLM_LICENSE_FILE=/efs/auto/dev_ops/mosek/mosek.lic
