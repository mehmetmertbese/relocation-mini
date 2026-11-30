#!/usr/bin/env bash
# Install packages only (used when the profile's autoStart parameter is off).
source /local/repository/scripts/common.sh
exec > >(tee -a "$LOG_DIR/setup.log") 2>&1
install_base
log "base install done; run setup-cp.sh or setup-upf.sh <edge|central> [upf-ref] by hand"
