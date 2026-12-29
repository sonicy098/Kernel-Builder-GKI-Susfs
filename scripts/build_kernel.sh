#!/usr/bin/env bash
# scripts/build_kernel.sh
set -euo pipefail

ENABLE_NOMOUNT=${ENABLE_NOMOUNT:-false}
ENABLE_NET_OPTS=${ENABLE_NET_OPTS:-false}
BASE_VER=${BASE_VER:-}
CUSTOM_UNAME_R=${CUSTOM_UNAME_R:-}
CUSTOM_KERNEL_RELEASE=${CUSTOM_KERNEL_RELEASE:-}

echo "=== Initializing Execution Engine ==="

cd kernel_workspace
mkdir -p ../out out/dist

# Format exact UTC timestamp string (e.g. "Thu Sep  3 03:59:00 UTC 2026")
BUILD_TIMESTAMP="$(LC_ALL=C date -u -d "@${OFFICIAL_DATE}" '+%a %b %e %H:%M:%S UTC %Y')"
echo ">>> Target Build Timestamp: ${BUILD_TIMESTAMP}"
echo ">>> Target Release Suffix : -g${OFFICIAL_HASH}"

echo ">>> Hard-stamping release suffix and timestamp into Kleaf & Kbuild scripts (BASE_VER=${BASE_VER})..."

# 1. Release Suffix (-g<hash>-ab<id>): Branch by BASE_VER to prevent double-stamping
if [ "$BASE_VER" = "6.6" ] || [ "$BASE_VER" = "6.12" ] || [ "$BASE_VER" = "6.18" ]; then
    if [ -f "build/kernel/kleaf/impl/stamp.bzl" ]; then
        sed -i "s/stable_scmversion_cmd = _get_status_at_path.*/stable_scmversion_cmd = \"echo -g${OFFICIAL_HASH}\"/g" build/kernel/kleaf/impl/stamp.bzl
        sed -i "s/-maybe-dirty//g" build/kernel/kleaf/impl/stamp.bzl
        echo "  -> Patched stamp.bzl scmversion for $BASE_VER"
    fi
else
    if [ -f "common/scripts/setlocalversion" ]; then
        sed -i 's/echo "\$res"/res="${res%%-g*}"; res="${res%-maybe-dirty}"; res="${res%-dirty}"; echo "${res}-g'"${OFFICIAL_HASH}"'"/g' common/scripts/setlocalversion
        sed -i 's/echo "\${res}"/res="${res%%-g*}"; res="${res%-maybe-dirty}"; res="${res%-dirty}"; echo "${res}-g'"${OFFICIAL_HASH}"'"/g' common/scripts/setlocalversion
        echo "  -> Patched setlocalversion tail for $BASE_VER:"
        tail -n 3 common/scripts/setlocalversion || true
    fi
fi


# 2. Resolve Android GKI metadata and optionally override the complete UTS_RELEASE.
if [ ! -f "common/build.config.common" ]; then
    echo "[-] common/build.config.common is missing; cannot determine Android/KMI identity." >&2
    exit 1
fi
KERNEL_BRANCH="$(sed -nE 's/^BRANCH="?([^"]+)"?$/\1/p' common/build.config.common | head -n 1)"
KERNEL_KMI_GENERATION="$(sed -nE 's/^KMI_GENERATION="?([^"]+)"?$/\1/p' common/build.config.common | head -n 1)"
if [[ ! "$KERNEL_BRANCH" =~ ^android[0-9]+-[0-9]+\.[0-9]+$ ]]; then
    echo "[-] Unsupported or missing Android GKI BRANCH: '$KERNEL_BRANCH'" >&2
    exit 1
fi
ANDROID_RELEASE="$(printf '%s' "$KERNEL_BRANCH" | cut -d- -f1)"
BRANCH_KERNEL_FAMILY="$(printf '%s' "$KERNEL_BRANCH" | cut -d- -f2)"
if [ "$BRANCH_KERNEL_FAMILY" != "$BASE_VER" ]; then
    echo "[-] Source BRANCH family ($BRANCH_KERNEL_FAMILY) does not match selected kernel family ($BASE_VER)." >&2
    exit 1
fi
if [[ ! "$KERNEL_KMI_GENERATION" =~ ^[0-9]+$ ]]; then
    echo "[-] Invalid or missing KMI_GENERATION: '$KERNEL_KMI_GENERATION'" >&2
    exit 1
fi
export BRANCH="$KERNEL_BRANCH"
export KMI_GENERATION="$KERNEL_KMI_GENERATION"
echo ">>> Android GKI identity: BRANCH=$BRANCH, ANDROID_RELEASE=$ANDROID_RELEASE, KMI_GENERATION=$KMI_GENERATION"

if [ -z "$CUSTOM_UNAME_R" ]; then
    echo ">>> Custom uname is empty; preserving the source-generated GKI release."
else
    CUSTOM_UNAME_R="$(printf '%s' "$CUSTOM_UNAME_R" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [[ ! "$CUSTOM_UNAME_R" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-[A-Za-z0-9._+-]+)?$ ]]; then
        echo "[-] Invalid custom uname -r: '$CUSTOM_UNAME_R'" >&2
        echo "    Expected a complete Android GKI release, e.g. 5.10.226-android12-9-00047-g<hash>-ab<id>." >&2
        exit 1
    fi
    CUSTOM_BASE_VER="$(printf '%s' "$CUSTOM_UNAME_R" | sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/')"
    if [ "$CUSTOM_BASE_VER" != "$BASE_VER" ]; then
        echo "[-] Custom uname major.minor ($CUSTOM_BASE_VER) does not match selected kernel family ($BASE_VER)." >&2
        exit 1
    fi
    CUSTOM_GKI_PATTERN="-$ANDROID_RELEASE-$KERNEL_KMI_GENERATION(-|$)"
    if [[ ! "$CUSTOM_UNAME_R" =~ $CUSTOM_GKI_PATTERN ]]; then
        echo "[-] Custom uname must retain Android/KMI identity $ANDROID_RELEASE-$KERNEL_KMI_GENERATION for this source branch." >&2
        exit 1
    fi
    if [ "${#CUSTOM_UNAME_R}" -gt 64 ]; then
        echo "[-] Custom uname -r exceeds Linux UTS_RELEASE's 64-byte limit." >&2
        exit 1
    fi
    export CUSTOM_KERNEL_RELEASE="$CUSTOM_UNAME_R"
    echo ">>> Applying complete custom UTS_RELEASE: $CUSTOM_KERNEL_RELEASE"
    python3 - <<'PY'
from pathlib import Path
import re
makefile = Path("common/Makefile")
if not makefile.is_file():
    raise SystemExit("[-] common/Makefile is missing; cannot apply custom uname.")
content = makefile.read_text()
if "BEGIN CUSTOM_KERNEL_RELEASE OVERRIDE" in content:
    raise SystemExit("[-] Custom uname override block already exists in common/Makefile.")
target = re.search(r"(?m)^include/config/kernel\.release[ \t]*:", content)
if not target:
    raise SystemExit("[-] Could not locate include/config/kernel.release rule in common/Makefile.")
if not re.search(r"(?m)^filechk_kernel\.release[ \t]*=", content):
    raise SystemExit("[-] common/Makefile does not define filechk_kernel.release.")
override = """
# BEGIN CUSTOM_KERNEL_RELEASE OVERRIDE
ifneq ($(strip $(CUSTOM_KERNEL_RELEASE)),)
filechk_kernel.release = echo "$(CUSTOM_KERNEL_RELEASE)"
endif
# END CUSTOM_KERNEL_RELEASE OVERRIDE

"""
content = content[:target.start()] + override + content[target.start():]
makefile.write_text(content)
PY
fi

# Reassert Android/KMI arguments at the exact Kbuild release-generation point.
python3 - "$KERNEL_BRANCH" "$KERNEL_KMI_GENERATION" <<'PY'
from pathlib import Path
import re
import sys

branch, kmi_generation = sys.argv[1:3]
if not re.fullmatch(r"android[0-9]+-[0-9]+\.[0-9]+", branch):
    raise SystemExit(f"[-] Invalid Android branch for kernel.release: {branch!r}")
if not re.fullmatch(r"[0-9]+", kmi_generation):
    raise SystemExit(f"[-] Invalid KMI generation for kernel.release: {kmi_generation!r}")

makefile = Path("common/Makefile")
if not makefile.is_file():
    raise SystemExit("[-] common/Makefile is missing.")
content = makefile.read_text()
marker = "BEGIN ANDROID_GKI_KERNEL_RELEASE OVERRIDE"
if marker in content:
    raise SystemExit("[-] Android GKI kernel.release override already exists.")

target = re.search(r"(?m)^include/config/kernel[.]release[ ]*:", content)
if not target or not re.search(r"(?m)^filechk_kernel[.]release[ ]*=", content):
    raise SystemExit("[-] Could not locate kernel.release definition and target in common/Makefile.")

override = f"""
# {marker}
ifeq ($(strip $(CUSTOM_KERNEL_RELEASE)),)
filechk_kernel.release = echo "$(KERNELVERSION)$$($(CONFIG_SHELL) $(srctree)/scripts/setlocalversion $(srctree) {branch} {kmi_generation})"
else
filechk_kernel.release = echo "$(CUSTOM_KERNEL_RELEASE)"
endif
# END {marker}

"""
content = content[:target.start()] + override + content[target.start():]
makefile.write_text(content)
PY

# 3. Build Timestamp (uname -v): common/init/Makefile (6.1 / 6.6 / 6.12 / 6.18) & mkcompile_h (5.10 / 5.15)
if [ -f "common/init/Makefile" ] && grep -q "^build-timestamp =" common/init/Makefile; then
    sed -i "s|^build-timestamp = .*|build-timestamp = ${BUILD_TIMESTAMP}|g" common/init/Makefile
    echo "  -> Patched common/init/Makefile:"
    grep -n "build-timestamp =" common/init/Makefile || true
elif [ -f "common/scripts/mkcompile_h" ]; then
    sed -i "s|TIMESTAMP=\$KBUILD_BUILD_TIMESTAMP|TIMESTAMP=\"${BUILD_TIMESTAMP}\"|g" common/scripts/mkcompile_h
    sed -i "s|TIMESTAMP=\`date\`|TIMESTAMP=\"${BUILD_TIMESTAMP}\"|g" common/scripts/mkcompile_h
    echo "  -> Patched common/scripts/mkcompile_h for $BASE_VER"
fi

echo ">>> Marking repo as clean (sanitizes all custom configuration & source modifications)..."
# Dynamically safeguards all modifications 
git -C common ls-files -m | xargs -r git -C common update-index --assume-unchanged

# Build method 
if [ "$BASE_VER" != "5.10" ] && [ -f "tools/bazel" ]; then
    echo ">>> Modern Kleaf/Bazel ecosystem detected for $BASE_VER..."
    
    # 5.15 Kleaf doesn't support the --notrim wrapper flag. 
    # (configure_kconfigs.sh handles it physically via the dictionary injection)
    TRIM_FLAGS=""
    if [ "$BASE_VER" = "5.15" ]; then
        echo "  -> 5.15 detected. Relying on physical Bazel dictionary patch (omitting --notrim)..."
    else
        TRIM_FLAGS="--notrim"
    fi
    
    # Enforce standard sandboxing, disable trimming dynamically, and inject MAKEFLAGS
    tools/bazel run --config=stamp \
      $TRIM_FLAGS \
      --action_env=SOURCE_DATE_EPOCH="$OFFICIAL_DATE" \
      --action_env=KBUILD_BUILD_TIMESTAMP="$BUILD_TIMESTAMP" \
      --action_env=BRANCH="${BRANCH:-}" \
      --action_env=KMI_GENERATION="${KMI_GENERATION:-}" \
      --action_env=CUSTOM_KERNEL_RELEASE="${CUSTOM_KERNEL_RELEASE:-}" \
      --action_env=STABLE_BUILD_VERSION="-g$OFFICIAL_HASH" \
      --action_env=KLEAF_KERNEL_BUILD_VERSION="-g$OFFICIAL_HASH" \
      --action_env=KLEAF_SKIP_ABI_CHECKS=true \
      --action_env=KLEAF_USER=android-build \
      //common:kernel_aarch64_dist \
      -- \
      --destdir=out/dist
else
    echo ">>> Legacy Hermetic Make ecosystem detected (5.10 or fallback)..."
    
    mkdir -p out/dist
    export DIST_DIR="out/dist"
    
    # Export standard environment variables for legacy build.sh
    export KERNEL_DIR="common"
    export BUILD_CONFIG="common/build.config.gki.aarch64"
    export SOURCE_DATE_EPOCH="$OFFICIAL_DATE"
    export KBUILD_BUILD_TIMESTAMP="$BUILD_TIMESTAMP"
    
    # Retain native SCM suffix only when no complete custom release is requested.
    if [ -z "$CUSTOM_KERNEL_RELEASE" ]; then
        export EXTRA_LINUX_VERSION="-g${OFFICIAL_HASH}"
    fi
    
    # Run the legacy orchestration script
    if [ -f "build/build.sh" ]; then
        echo "[+] Invoking build/build.sh..."
        bash build/build.sh
    else
        echo "[-] ERROR: Legacy build/build.sh orchestrator not found!" >&2
        exit 1
    fi
fi

IMAGE_PATH="$(find out/dist -type f -name 'Image' -print -quit)"
if [ -z "${IMAGE_PATH}" ] || [ ! -f "${IMAGE_PATH}" ]; then
  echo "[-] No compilation Image produced!" >&2
  exit 1
fi

echo ">>> Selected Image: ${IMAGE_PATH}"

cp -f "${IMAGE_PATH}" ../out/Image

echo ">>> Extracting kernel runtime version string..."
KERNEL_VERSION_STRING="$(strings ../out/Image | grep -E "Linux version [0-9]" | head -n 1 || true)"
if [ -z "$KERNEL_VERSION_STRING" ]; then
    KERNEL_VERSION_STRING="$(strings ../out/Image | grep -i "Linux version" | head -n 1 || true)"
fi
KERNEL_RELEASE_FROM_BANNER=""
if [ -n "$KERNEL_VERSION_STRING" ]; then
    echo "    $KERNEL_VERSION_STRING"
    KERNEL_RELEASE_FROM_BANNER="$(printf '%s\n' "$KERNEL_VERSION_STRING" | sed -nE 's/.*Linux version ([^ ]+).*/\1/p')"
else
    echo "[-] Could not read the Linux version banner from the compiled Image." >&2
    exit 1
fi
if [ -n "$CUSTOM_KERNEL_RELEASE" ]; then
    if [ "$KERNEL_RELEASE_FROM_BANNER" != "$CUSTOM_KERNEL_RELEASE" ]; then
        echo "[-] Custom uname verification failed." >&2
        echo "    Expected: $CUSTOM_KERNEL_RELEASE" >&2
        echo "    Actual:   ${KERNEL_RELEASE_FROM_BANNER:-<unavailable>}" >&2
        exit 1
    fi
    echo ">>> [PASS] Compiled Image uname -r exactly matches the custom release."
else
    DEFAULT_RELEASE_PATTERN="^[0-9]+\.[0-9]+\.[0-9]+-$ANDROID_RELEASE-$KERNEL_KMI_GENERATION([-+._A-Za-z0-9]+)?$"
    if [[ ! "$KERNEL_RELEASE_FROM_BANNER" =~ $DEFAULT_RELEASE_PATTERN ]] ||
       [[ "$KERNEL_RELEASE_FROM_BANNER" != "$BASE_VER".* ]] ||
       [ "$(LC_ALL=C printf '%s' "$KERNEL_RELEASE_FROM_BANNER" | wc -c | tr -d ' ')" -gt 64 ]; then
        echo "[-] Default uname does not contain required Android/KMI identity $ANDROID_RELEASE-$KERNEL_KMI_GENERATION: $KERNEL_RELEASE_FROM_BANNER" >&2
        exit 1
    fi
    echo ">>> [PASS] Native Android GKI uname identity is valid: $KERNEL_RELEASE_FROM_BANNER"
fi

# --- DYNAMIC KCONFIG VALIDATION REPORT ---
if [ "$ENABLE_NOMOUNT" = "true" ] || [ "$ENABLE_NET_OPTS" = "true" ]; then
    echo "::group::Custom Kconfig Integration Report"
    echo ""
    echo "=============================================="
    echo " CUSTOM KCONFIG VALIDATION REPORT             "
    echo "=============================================="

    FRAGMENT_FILE="../tools/custom_combined.fragment"
    
    if [ ! -f "$FRAGMENT_FILE" ]; then
        echo "[-] Notice: tools/custom.fragment not found. Skipping validation."
    else
        # Locate the definitive compiled configuration source
        CONFIG_SRC=""
        if [ -f "out/dist/config.gz" ]; then
            CONFIG_SRC="out/dist/config.gz"
        elif [ -f "out/dist/.config" ]; then
            CONFIG_SRC="out/dist/.config"
        else
            CONFIG_SRC=$(find out/ -type f \( -name "config.gz" -o -name ".config" \) 2>/dev/null | head -n 1 || true)
        fi

        if [ -z "$CONFIG_SRC" ]; then
            echo "[!] WARN: Could not locate compiled kernel configuration target."
        else
            echo ">>> Extracting definitions from: $CONFIG_SRC"
            echo "----------------------------------------------"
            
            # Extract requested configs from fragment, ignoring comments and empty lines
            REQUESTED_CONFIGS=$(grep -E '^CONFIG_' "$FRAGMENT_FILE" | cut -d'=' -f1 || true)
            
            if [ -z "$REQUESTED_CONFIGS" ]; then
                echo "  [-] No active custom configs found in fragment."
            else
                for CFG in $REQUESTED_CONFIGS; do
                    # Search compiled config for the requested variable
                    if [[ "$CONFIG_SRC" == *.gz ]]; then
                        VAL=$(zgrep -E "^${CFG}=" "$CONFIG_SRC" | cut -d'=' -f2 || true)
                    else
                        VAL=$(grep -E "^${CFG}=" "$CONFIG_SRC" | cut -d'=' -f2 || true)
                    fi

                    # Print clean validation status
                    if [ "$VAL" = "y" ]; then
                        printf "  [ PASS ] %-40s = %s\n" "$CFG" "$VAL"
                    elif [ "$VAL" = "m" ]; then
                        printf "  [ WARN ] %-40s = %s (Module)\n" "$CFG" "$VAL"
                    else
                        printf "  [ DROP ] %-40s = MISSING/OVERRIDDEN\n" "$CFG"
                    fi
                done
            fi
        fi
    fi

    echo "=============================================="
    echo "::endgroup::"
fi

cd ..
echo ">>> Build execution loop completed"
