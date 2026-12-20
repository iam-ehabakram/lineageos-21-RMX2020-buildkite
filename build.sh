#!/bin/bash
# LineageOS 21 (Android 14) for the Realme C3 / RMX2020, built inside an
# ubuntu:22.04 container. The source tree lives on the job volume at /android.
#
# Trees: LineageOS 21.0 manifest; device from Rinto02's lineage-21.0 branch
# (the only Android 14 device tree for this phone that carries a lineage
# product target); kernel from Rinto02 `fourteen`; vendor and vendor-ims from
# sarthakroy2002 `fourteen`; mediatek trees from LineageOS at lineage-21.
#
# Lessons carried in from the LineageOS 18.1 and PixelOS 17 attempts:
#   - prune nothing from the synced tree except .repo and .git; every missing
#     file we deleted turned into a soong failure (clang, darwin prebuilts,
#     cts test data, vts testcases, qemu-kernel);
#   - signing keys are generated inside the tree and referenced with a path
#     relative to the source root, because soong's apex_key glob panics on
#     paths outside the tree;
#   - bulk output goes to a file, never the job log; fd 3 is the job log and
#     carries stage lines plus a two-minute heartbeat;
#   - the run log is kept as an artifact so the next failure is diagnosable.
#
# Build #3 proved the tree and out/ cannot share the 158G job volume: the tree
# is 92G and out/ was heading for about 98G, so the build was stopped at 65%
# with 2G free. out/ therefore lives on its own Buildkite cache volume mounted
# at /out (see pipeline.yml), and OUT_DIR points there.
set -eo pipefail
mkdir -p /artifacts /out
exec 3>&1
exec >> /artifacts/run.log 2>&1
export DEBIAN_FRONTEND=noninteractive
export TZ=UTC

export OUT_DIR=/out
echo "=== build started $(date -u +%H:%M:%S) on $(uname -m), $(nproc) cores, $(free -g | awk '/^Mem:/{print $2}')G ram, $(df -BG --output=avail /android | tail -1) free on /android, out/ disk $(df -BG --output=size,avail /out | tail -1)" >&3

stage() { echo; echo "########## $* ##########"; df -h /android /out | grep -v Filesystem; echo "=== stage: $* android_avail=$(df -BG --output=avail /android | tail -n 1 | tr -d ' ') out_avail=$(df -BG --output=avail /out | tail -n 1 | tr -d ' ')" >&3; }

on_exit() {
  rc=$?
  echo "=== build exited $rc at $(date -u +%H:%M:%S)" >&3
  {
    echo "=== exit code: $rc"
    echo "=== disk at exit:"; df -h /android || true
    echo "=== stage lines with free space at each stage:"
    grep -E '^=== (stage|sync watchdog|build watchdog)' /artifacts/run.log 2>/dev/null | tail -n 40 || true
    echo "=== biggest source-tree directories, measured before the build:"
    cat /artifacts/tree-size.txt 2>/dev/null || echo "(not measured)"
    echo "=== last 60 lines of the run log:"
    tail -n 60 /artifacts/run.log 2>/dev/null || true
    echo "=== last 200 lines of the build output:"
    tail -n 200 /artifacts/build.log 2>/dev/null || true
    echo "=== error lines from the build output (last 60):"
    grep -i -E "error:|fatal error|FAILED:|No such file|MISSING|No space left|ninja: build stopped|Killed|unbound variable" /artifacts/build.log /artifacts/run.log 2>/dev/null | tail -n 60 || true
  } >> /artifacts/diagnostics.txt
  # The build log is millions of lines; its summary is in the diagnostics and
  # the run log below stays as an artifact.
  rm -f /artifacts/build.log
  chmod -R a+rX /artifacts || true
}
trap on_exit EXIT

stage "check the out/ volume"
OUT_SIZE_G=$(df -BG --output=size /out | tail -n 1 | tr -dc '0-9' || echo 0)
OUT_FREE_G=$(df -BG --output=avail /out | tail -n 1 | tr -dc '0-9' || echo 0)
echo "=== /out is ${OUT_SIZE_G}G with ${OUT_FREE_G}G free; OUT_DIR=$OUT_DIR" >&3
if [ "${OUT_SIZE_G:-0}" -lt 100 ]; then
  echo "=== /out is only ${OUT_SIZE_G}G. The cache volume did not attach, and out/ needs about 98G,"
  echo "=== so the build would die on disk again. Stopping before the sync."
  echo "=== check the cache: block in pipeline.yml and that the agent mounted /cache/bkcache."
  exit 91
fi

stage "apt packages for Android 13"
apt-get update
apt-get install -y --no-install-recommends \
  bc bison build-essential curl flex g++-multilib gcc-multilib git git-lfs gnupg gperf \
  imagemagick lib32z1-dev libc6-dev-i386 libelf-dev libgl1-mesa-dev liblz4-tool \
  libncurses-dev libssl-dev libx11-dev libxml2 libxml2-utils lzop pngcrush python3 \
  python-is-python3 rsync schedtool squashfs-tools unzip cpio xz-utils zip zlib1g-dev \
  openjdk-11-jdk-headless openssl ca-certificates ca-certificates-java
# Legacy ncurses/tinfo sonames: the prebuilt host tools in an Android 13 tree
# still link against them. They exist on 22.04 but are not always in the
# default dependency set, so install them separately and never fail on them.
apt-get install -y --no-install-recommends libncurses5 libtinfo5 || echo "=== legacy ncurses not available, continuing"
apt-get clean
rm -rf /var/cache/apt/archives /var/lib/apt/lists/*
find /usr/share/doc /usr/share/man /usr/share/info -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
echo "=== free after the package cleanup: $(df -BG --output=avail /android | tail -1)" >&3
update-ca-certificates -f >&3 2>&1 || true
java -version >&3 2>&1 || true

stage "repo tool"
curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o /usr/local/bin/repo
chmod a+x /usr/local/bin/repo
repo --version | head -n 2

stage "repo init (lineage-21.0)"
mkdir -p /android
cd /android
git config --global user.name "iam-ehabakram"
git config --global user.email "ehabakram2010@gmail.com"
git config --global color.ui false
# -g default,-darwin only skips the macOS prebuilts at sync time; nothing is
# deleted from the tree afterwards.
repo init -u https://github.com/LineageOS/android.git -b lineage-21.0 --git-lfs --depth=1 -g default,-darwin

mkdir -p .repo/local_manifests
cat > .repo/local_manifests/rmx2020.xml <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<manifest>
  <remote name="rinto" fetch="https://github.com/Rinto02" />
  <remote name="sarthak" fetch="https://github.com/sarthakroy2002" />
  <remote name="los" fetch="https://github.com/LineageOS" />
  <project path="device/realme/RMX2020" name="device_realme_RMX2020_Matrixx" remote="rinto" revision="lineage-21.0" clone-depth="1" />
  <project path="kernel/realme/RMX2020" name="kernel_realme_RMX2020" remote="rinto" revision="fourteen" clone-depth="1" />
  <project path="vendor/realme/RMX2020" name="vendor_realme_RMX2020" remote="sarthak" revision="fourteen" clone-depth="1" />
  <project path="vendor/realme/RMX2020-ims" name="vendor_realme_RMX2020-ims" remote="sarthak" revision="fourteen" clone-depth="1" />
  <project path="hardware/mediatek" name="android_hardware_mediatek" remote="los" revision="lineage-21" clone-depth="1" />
  <project path="device/mediatek/sepolicy_vndr" name="android_device_mediatek_sepolicy_vndr" remote="los" revision="lineage-21" clone-depth="1" />
</manifest>
XML
echo "=== local manifest in place"
cat .repo/local_manifests/rmx2020.xml

stage "repo sync"
( while :; do
    sleep 120
    avail=$(df -BG --output=avail /android | tail -n 1 | tr -dc '0-9' || true)
    msg="=== sync watchdog $(date -u +%H:%M:%S) free=${avail}G tree=$(du -sBG /android 2>/dev/null | cut -f1 || true)"; echo "$msg"; echo "$msg" >&3
    if [ "${avail:-999}" -lt 10 ]; then
      echo "=== under 10G free, stopping the sync so this log survives"
      df -h /android
      pkill -f "repo sync" || true
    fi
  done ) &
SYNC_WATCH=$!
sync_rc=0
repo sync -c -j8 --force-sync --no-clone-bundle --no-tags --optimized-fetch --prune || sync_rc=$?
kill "$SYNC_WATCH" 2>/dev/null || true
if [ "$sync_rc" -ne 0 ]; then
  echo "=== repo sync exited $sync_rc"
  df -h /android
  exit "$sync_rc"
fi
echo "=== disk after sync"; df -h /android
du -sh /android /android/.repo 2>/dev/null || true

stage "measure the synced tree (nothing is deleted)"
# No cleanup at all: .repo and every project's .git stay in place. The
# packaging stage runs `repo manifest -r`, which needs the repo tool, the
# manifests and the git HEAD of every project, and each attempt to trim that
# metadata cost a whole build. out/ lives on its own volume now, so the job
# volume only has to hold the synced tree: about 130G of 158G, roughly 28G free.
cd /android
du -sh /android /android/.repo 2>/dev/null || true
echo "=== nothing pruned: .repo and every .git are left in place"
echo "=== .repo/repo/repo present:"; ls -l .repo/repo/repo 2>/dev/null || echo "MISSING .repo/repo/repo"
echo "=== .repo/manifests:"; ls .repo/manifests 2>/dev/null | head -n 5 || echo "MISSING .repo/manifests"
echo "=== biggest directories left"
du -sh /android/* 2>/dev/null | sort -h | tail -n 12 | tee /artifacts/tree-size.txt || true
echo "=== disk after the cleanup"; df -h /android

stage "measure the tree and decide whether there is room to build"
FREE_G=$(df -BG --output=avail /android | tail -n 1 | tr -dc '0-9' || echo 0)
TREE_G=$(du -sBG /android 2>/dev/null | cut -f1 | tr -dc '0-9' || echo 0)
echo "=== tree ${TREE_G}G, free ${FREE_G}G on the volume" >&3
if [ "${FREE_G:-0}" -lt 15 ]; then
  echo "=== only ${FREE_G}G free on /android after the sync; the tree itself needs headroom."
  echo "=== stopping before the build so the log survives."
  exit 90
fi
OUT_FREE_G=$(df -BG --output=avail /out | tail -n 1 | tr -dc '0-9' || echo 0)
echo "=== gate: tree ${TREE_G}G with ${FREE_G}G free on /android, out/ volume has ${OUT_FREE_G}G free" >&3
if [ "${OUT_FREE_G:-0}" -lt 85 ]; then
  echo "=== the out/ volume has only ${OUT_FREE_G}G free and a full Android 14 build needs about 98G."
  echo "=== stopping before the build."
  exit 92
fi
echo "=== headroom is fine, going into the build" >&3

stage "signing keys inside the tree"
# soong's apex_key glob panics when PRODUCT_DEFAULT_DEV_CERTIFICATE points
# outside the source tree, so the throwaway keys live in the device tree and
# are referenced relative to the source root. Every key name that the tree's
# own build/make/target/product/security ships has to exist here too: pointing
# PRODUCT_DEFAULT_DEV_CERTIFICATE at this directory makes the build look for
# its siblings, and build #2 died on the missing sdk_sandbox.x509.pem.
SEC=device/realme/RMX2020/security
SRCSEC=build/make/target/product/security
mkdir -p "$SEC"
if [ -d "$SRCSEC" ]; then
  for src in "$SRCSEC"/*.x509.pem; do
    [ -e "$src" ] || continue
    name=$(basename "$src" .x509.pem)
    [ -f "$SEC/$name.x509.pem" ] && continue
    openssl genrsa -3 -out "$SEC/$name.pem" 2048 2>/dev/null
    openssl pkcs8 -in "$SEC/$name.pem" -topk8 -outform DER -nocrypt -out "$SEC/$name.pk8"
    openssl req -new -x509 -key "$SEC/$name.pem" -out "$SEC/$name.x509.pem" -days 10000 -subj "/CN=$name/"
    echo "generated $SEC/$name"
  done
else
  echo "=== WARNING: $SRCSEC not found, cannot discover the key names"
fi
# Any non-pem key material (fsverity-release.x509.der) is copied as-is; it is
# public verification material, not a secret.
cp -n "$SRCSEC"/*.der "$SEC"/ 2>/dev/null || true
ls -1 "$SEC" | tr '\n' ' '; echo
PM=device/realme/RMX2020/lineage_RMX2020.mk
if [ -f "$PM" ]; then
  if grep -q PRODUCT_DEFAULT_DEV_CERTIFICATE "$PM"; then
    echo "=== $PM already sets PRODUCT_DEFAULT_DEV_CERTIFICATE"
  else
    printf '\n# throwaway signing keys generated inside the tree by the build script\nPRODUCT_DEFAULT_DEV_CERTIFICATE := device/realme/RMX2020/security/platform\n' >> "$PM"
    echo "=== set PRODUCT_DEFAULT_DEV_CERTIFICATE in $PM"
  fi
else
  echo "=== WARNING: $PM not found"
fi

stage "check the trees landed"
for f in build/envsetup.sh \
         device/realme/RMX2020/lineage_RMX2020.mk \
         device/realme/RMX2020/device.mk \
         device/realme/RMX2020/BoardConfig.mk \
         vendor/realme/RMX2020/RMX2020-vendor.mk \
         vendor/realme/RMX2020-ims/RMX2020-ims.mk \
         kernel/realme/RMX2020/arch/arm64/configs/RMX2020_defconfig \
         hardware/mediatek/Android.bp \
         device/mediatek/sepolicy_vndr/SEPolicy.mk \
         .repo/repo/repo \
         .repo/manifests/default.xml; do
  if [ -e "$f" ]; then echo "HAVE $f"; else echo "MISSING $f"; exit 1; fi
done

stage "lunch and build"
cd /android
# LineageOS 21 (Android 14) for the Realme C3 / RMX2020, built inside an
# ubuntu:22.04 container. The source tree lives on the job volume at /android.
#
# Trees: LineageOS 21.0 manifest; device from Rinto02's lineage-21.0 branch
# (the only Android 14 device tree for this phone that carries a lineage
# product target); kernel from Rinto02 `fourteen`; vendor and vendor-ims from
# sarthakroy2002 `fourteen`; mediatek trees from LineageOS at lineage-21.
#
# Lessons carried in from the LineageOS 18.1 and PixelOS 17 attempts:
#   - prune nothing at all from the synced tree, not even .repo or the project
#     git directories: every file we deleted turned into a soong failure
#     (clang, darwin prebuilts, cts test data, vts testcases, qemu-kernel), and
#     trimming .repo broke `repo manifest -r` in the packaging stage;
#   - signing keys are generated inside the tree and referenced with a path
#     relative to the source root, because soong's apex_key glob panics on
#     paths outside the tree;
#   - bulk output goes to a file, never the job log; fd 3 is the job log and
#     carries stage lines plus a two-minute heartbeat;
#   - the run log is kept as an artifact so the next failure is diagnosable.
#
# Build #3 proved the tree and out/ cannot share the 158G job volume: the tree
# is 92G and out/ was heading for about 98G, so the build was stopped at 65%
# with 2G free. out/ therefore lives on its own Buildkite cache volume mounted
# at /out (see pipeline.yml), and OUT_DIR points there.
set -eo pipefail
mkdir -p /artifacts /out
exec 3>&1
exec >> /artifacts/run.log 2>&1
export DEBIAN_FRONTEND=noninteractive
export TZ=UTC

export OUT_DIR=/out
echo "=== build started $(date -u +%H:%M:%S) on $(uname -m), $(nproc) cores, $(free -g | awk '/^Mem:/{print $2}')G ram, $(df -BG --output=avail /android | tail -1) free on /android, out/ disk $(df -BG --output=size,avail /out | tail -1)" >&3

stage() { echo; echo "########## $* ##########"; df -h /android /out | grep -v Filesystem; echo "=== stage: $* android_avail=$(df -BG --output=avail /android | tail -n 1 | tr -d ' ') out_avail=$(df -BG --output=avail /out | tail -n 1 | tr -d ' ')" >&3; }

on_exit() {
  rc=$?
  echo "=== build exited $rc at $(date -u +%H:%M:%S)" >&3
  {
    echo "=== exit code: $rc"
    echo "=== disk at exit:"; df -h /android || true
    echo "=== stage lines with free space at each stage:"
    grep -E '^=== (stage|sync watchdog|build watchdog)' /artifacts/run.log 2>/dev/null | tail -n 40 || true
    echo "=== biggest source-tree directories, measured before the build:"
    cat /artifacts/tree-size.txt 2>/dev/null || echo "(not measured)"
    echo "=== last 60 lines of the run log:"
    tail -n 60 /artifacts/run.log 2>/dev/null || true
    echo "=== last 200 lines of the build output:"
    tail -n 200 /artifacts/build.log 2>/dev/null || true
    echo "=== error lines from the build output (last 60):"
    grep -i -E "error:|fatal error|FAILED:|No such file|MISSING|No space left|ninja: build stopped|Killed|unbound variable" /artifacts/build.log /artifacts/run.log 2>/dev/null | tail -n 60 || true
  } >> /artifacts/diagnostics.txt
  # The build log is millions of lines; its summary is in the diagnostics and
  # the run log below stays as an artifact.
  rm -f /artifacts/build.log
  chmod -R a+rX /artifacts || true
}
trap on_exit EXIT

stage "check the out/ volume"
OUT_SIZE_G=$(df -BG --output=size /out | tail -n 1 | tr -dc '0-9' || echo 0)
OUT_FREE_G=$(df -BG --output=avail /out | tail -n 1 | tr -dc '0-9' || echo 0)
echo "=== /out is ${OUT_SIZE_G}G with ${OUT_FREE_G}G free; OUT_DIR=$OUT_DIR" >&3
if [ "${OUT_SIZE_G:-0}" -lt 100 ]; then
  echo "=== /out is only ${OUT_SIZE_G}G. The cache volume did not attach, and out/ needs about 98G,"
  echo "=== so the build would die on disk again. Stopping before the sync."
  echo "=== check the cache: block in pipeline.yml and that the agent mounted /cache/bkcache."
  exit 91
fi

stage "apt packages for Android 13"
apt-get update
apt-get install -y --no-install-recommends \
  bc bison build-essential curl flex g++-multilib gcc-multilib git git-lfs gnupg gperf \
  imagemagick lib32z1-dev libc6-dev-i386 libelf-dev libgl1-mesa-dev liblz4-tool \
  libncurses-dev libssl-dev libx11-dev libxml2 libxml2-utils lzop pngcrush python3 \
  python-is-python3 rsync schedtool squashfs-tools unzip cpio xz-utils zip zlib1g-dev \
  openjdk-11-jdk-headless openssl ca-certificates ca-certificates-java
# Legacy ncurses/tinfo sonames: the prebuilt host tools in an Android 13 tree
# still link against them. They exist on 22.04 but are not always in the
# default dependency set, so install them separately and never fail on them.
apt-get install -y --no-install-recommends libncurses5 libtinfo5 || echo "=== legacy ncurses not available, continuing"
apt-get clean
rm -rf /var/cache/apt/archives /var/lib/apt/lists/*
find /usr/share/doc /usr/share/man /usr/share/info -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
echo "=== free after the package cleanup: $(df -BG --output=avail /android | tail -1)" >&3
update-ca-certificates -f >&3 2>&1 || true
java -version >&3 2>&1 || true

stage "repo tool"
curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o /usr/local/bin/repo
chmod a+x /usr/local/bin/repo
repo --version | head -n 2

stage "repo init (lineage-21.0)"
mkdir -p /android
cd /android
git config --global user.name "iam-ehabakram"
git config --global user.email "ehabakram2010@gmail.com"
git config --global color.ui false
# -g default,-darwin only skips the macOS prebuilts at sync time; nothing is
# deleted from the tree afterwards.
repo init -u https://github.com/LineageOS/android.git -b lineage-21.0 --git-lfs --depth=1 -g default,-darwin

mkdir -p .repo/local_manifests
cat > .repo/local_manifests/rmx2020.xml <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<manifest>
  <remote name="rinto" fetch="https://github.com/Rinto02" />
  <remote name="sarthak" fetch="https://github.com/sarthakroy2002" />
  <remote name="los" fetch="https://github.com/LineageOS" />
  <project path="device/realme/RMX2020" name="device_realme_RMX2020_Matrixx" remote="rinto" revision="lineage-21.0" clone-depth="1" />
  <project path="kernel/realme/RMX2020" name="kernel_realme_RMX2020" remote="rinto" revision="fourteen" clone-depth="1" />
  <project path="vendor/realme/RMX2020" name="vendor_realme_RMX2020" remote="sarthak" revision="fourteen" clone-depth="1" />
  <project path="vendor/realme/RMX2020-ims" name="vendor_realme_RMX2020-ims" remote="sarthak" revision="fourteen" clone-depth="1" />
  <project path="hardware/mediatek" name="android_hardware_mediatek" remote="los" revision="lineage-21" clone-depth="1" />
  <project path="device/mediatek/sepolicy_vndr" name="android_device_mediatek_sepolicy_vndr" remote="los" revision="lineage-21" clone-depth="1" />
</manifest>
XML
echo "=== local manifest in place"
cat .repo/local_manifests/rmx2020.xml

stage "repo sync"
( while :; do
    sleep 120
    avail=$(df -BG --output=avail /android | tail -n 1 | tr -dc '0-9' || true)
    msg="=== sync watchdog $(date -u +%H:%M:%S) free=${avail}G tree=$(du -sBG /android 2>/dev/null | cut -f1 || true)"; echo "$msg"; echo "$msg" >&3
    if [ "${avail:-999}" -lt 10 ]; then
      echo "=== under 10G free, stopping the sync so this log survives"
      df -h /android
      pkill -f "repo sync" || true
    fi
  done ) &
SYNC_WATCH=$!
sync_rc=0
repo sync -c -j8 --force-sync --no-clone-bundle --no-tags --optimized-fetch --prune || sync_rc=$?
kill "$SYNC_WATCH" 2>/dev/null || true
if [ "$sync_rc" -ne 0 ]; then
  echo "=== repo sync exited $sync_rc"
  df -h /android
  exit "$sync_rc"
fi
echo "=== disk after sync"; df -h /android
du -sh /android /android/.repo 2>/dev/null || true

stage "measure the synced tree (nothing is deleted)"
# No cleanup at all: .repo and every project's .git stay in place. The
# packaging stage runs `repo manifest -r`, which needs the repo tool, the
# manifests and the git HEAD of every project, and each attempt to trim that
# metadata cost a whole build. out/ lives on its own volume now, so the job
# volume only has to hold the synced tree: about 130G of 158G, roughly 28G free.
cd /android
du -sh /android /android/.repo 2>/dev/null || true
echo "=== nothing pruned: .repo and every .git are left in place"
echo "=== .repo/repo/repo present:"; ls -l .repo/repo/repo 2>/dev/null || echo "MISSING .repo/repo/repo"
echo "=== .repo/manifests:"; ls .repo/manifests 2>/dev/null | head -n 5 || echo "MISSING .repo/manifests"
echo "=== biggest directories in the tree"
du -sh /android/* 2>/dev/null | sort -h | tail -n 12 | tee /artifacts/tree-size.txt || true
echo "=== disk after the measurement"; df -h /android

stage "measure the tree and decide whether there is room to build"
FREE_G=$(df -BG --output=avail /android | tail -n 1 | tr -dc '0-9' || echo 0)
TREE_G=$(du -sBG /android 2>/dev/null | cut -f1 | tr -dc '0-9' || echo 0)
echo "=== tree ${TREE_G}G, free ${FREE_G}G on the volume" >&3
if [ "${FREE_G:-0}" -lt 15 ]; then
  echo "=== only ${FREE_G}G free on /android after the sync; the tree itself needs headroom."
  echo "=== stopping before the build so the log survives."
  exit 90
fi
OUT_FREE_G=$(df -BG --output=avail /out | tail -n 1 | tr -dc '0-9' || echo 0)
echo "=== gate: tree ${TREE_G}G with ${FREE_G}G free on /android, out/ volume has ${OUT_FREE_G}G free" >&3
if [ "${OUT_FREE_G:-0}" -lt 85 ]; then
  echo "=== the out/ volume has only ${OUT_FREE_G}G free and a full Android 14 build needs about 98G."
  echo "=== stopping before the build."
  exit 92
fi
echo "=== headroom is fine, going into the build" >&3

stage "signing keys inside the tree"
# soong's apex_key glob panics when PRODUCT_DEFAULT_DEV_CERTIFICATE points
# outside the source tree, so the throwaway keys live in the device tree and
# are referenced relative to the source root. Every key name that the tree's
# own build/make/target/product/security ships has to exist here too: pointing
# PRODUCT_DEFAULT_DEV_CERTIFICATE at this directory makes the build look for
# its siblings, and build #2 died on the missing sdk_sandbox.x509.pem.
SEC=device/realme/RMX2020/security
SRCSEC=build/make/target/product/security
mkdir -p "$SEC"
if [ -d "$SRCSEC" ]; then
  for src in "$SRCSEC"/*.x509.pem; do
    [ -e "$src" ] || continue
    name=$(basename "$src" .x509.pem)
    [ -f "$SEC/$name.x509.pem" ] && continue
    openssl genrsa -3 -out "$SEC/$name.pem" 2048 2>/dev/null
    openssl pkcs8 -in "$SEC/$name.pem" -topk8 -outform DER -nocrypt -out "$SEC/$name.pk8"
    openssl req -new -x509 -key "$SEC/$name.pem" -out "$SEC/$name.x509.pem" -days 10000 -subj "/CN=$name/"
    echo "generated $SEC/$name"
  done
else
  echo "=== WARNING: $SRCSEC not found, cannot discover the key names"
fi
# Any non-pem key material (fsverity-release.x509.der) is copied as-is; it is
# public verification material, not a secret.
cp -n "$SRCSEC"/*.der "$SEC"/ 2>/dev/null || true
ls -1 "$SEC" | tr '\n' ' '; echo
PM=device/realme/RMX2020/lineage_RMX2020.mk
if [ -f "$PM" ]; then
  if grep -q PRODUCT_DEFAULT_DEV_CERTIFICATE "$PM"; then
    echo "=== $PM already sets PRODUCT_DEFAULT_DEV_CERTIFICATE"
  else
    printf '\n# throwaway signing keys generated inside the tree by the build script\nPRODUCT_DEFAULT_DEV_CERTIFICATE := device/realme/RMX2020/security/platform\n' >> "$PM"
    echo "=== set PRODUCT_DEFAULT_DEV_CERTIFICATE in $PM"
  fi
else
  echo "=== WARNING: $PM not found"
fi

stage "check the trees landed"
for f in build/envsetup.sh \
         device/realme/RMX2020/lineage_RMX2020.mk \
         device/realme/RMX2020/device.mk \
         device/realme/RMX2020/BoardConfig.mk \
         vendor/realme/RMX2020/RMX2020-vendor.mk \
         vendor/realme/RMX2020-ims/RMX2020-ims.mk \
         kernel/realme/RMX2020/arch/arm64/configs/RMX2020_defconfig \
         hardware/mediatek/Android.bp \
         device/mediatek/sepolicy_vndr/SEPolicy.mk \
         .repo/repo/repo \
         .repo/manifests/default.xml; do
  if [ -e "$f" ]; then echo "HAVE $f"; else echo "MISSING $f"; exit 1; fi
done

stage "lunch and build"
cd /android
export USE_CCACHE=0
export WITH_DEXPREOPT=false
export _JAVA_OPTIONS="-Xmx6g"
export LC_ALL=C
# Insurance for the 32G shape: keep Go's heap under a soft limit so soong
# collects instead of being OOM-killed the way PixelOS 17 was.
export GOMEMLIMIT=26GiB
echo "=== GOMEMLIMIT=$GOMEMLIMIT, ram: $(free -m | awk '/^Mem:/{print $2"MB"}')" >&3
source build/envsetup.sh
# Android 14 (lineage-21) refuses the two-part combo: lunch wants
# <product>-<release>-<variant>. The release config is whatever the tree ships
# under build/release/aconfig, so read it there and fall back through the known
# Android 14 configs rather than hard-coding one.
REL_TAG=$(ls build/release/aconfig/ 2>/dev/null | grep -E '^(ap|bp|cp)[0-9][a-z]?$' | sort | tail -n 1 || true)
echo "=== release config from the tree: ${REL_TAG:-none found}" >&3
TARGET_PRODUCT=""
for tag in ${REL_TAG:-} bp1a ap2a ap1a udc; do
  [ -n "$tag" ] || continue
  echo "=== trying lunch lineage_RMX2020-${tag}-userdebug"
  # Not piped: lunch has to run in this shell or TARGET_PRODUCT never gets set.
  lunch "lineage_RMX2020-${tag}-userdebug" > /artifacts/lunch.log 2>&1 || true
  tail -n 8 /artifacts/lunch.log
  if [ "${TARGET_PRODUCT:-}" = "lineage_RMX2020" ]; then
    echo "=== lunch accepted lineage_RMX2020-${tag}-userdebug" >&3
    break
  fi
  echo "=== lineage_RMX2020-${tag}-userdebug was not accepted"
done
if [ "${TARGET_PRODUCT:-}" != "lineage_RMX2020" ]; then
  echo "=== no lunch combo was accepted, stopping"
  echo "=== available products:"; ls device/realme/RMX2020/*.mk 2>/dev/null || true
  exit 1
fi
echo "TARGET_PRODUCT=$TARGET_PRODUCT TARGET_BUILD_VARIANT=$TARGET_BUILD_VARIANT"

( while :; do
    sleep 120
    avail=$(df -BG --output=avail /out 2>/dev/null | tail -n 1 | tr -dc '0-9' || true)
    aavail=$(df -BG --output=avail /android 2>/dev/null | tail -n 1 | tr -dc '0-9' || true)
    last=$(grep -aF -- ']' /artifacts/build.log 2>/dev/null | grep -aE '^\[[ 0-9]+%' | tail -n 1 | cut -c1-120 || true)
    load=$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || true)
    mem=$(free -m 2>/dev/null | awk '/^Mem:/{print $7"MB available"}' || true)
    msg="=== build watchdog $(date -u +%H:%M:%S) out_free=${avail}G android_free=${aavail}G load=${load} ${mem} last: ${last:-no output yet}"
    echo "$msg"; echo "$msg" >&3
    if [ "${avail:-999}" -lt 12 ] && [ -d "$OUT_DIR/target/product/RMX2020/obj/KERNEL_OBJ" ] && [ -f "$OUT_DIR/target/product/RMX2020/kernel" ]; then
      echo "=== reclaiming the kernel object dir, the kernel image is already built"
      du -sh "$OUT_DIR/target/product/RMX2020/obj/KERNEL_OBJ" 2>/dev/null || true
      rm -rf "$OUT_DIR/target/product/RMX2020/obj/KERNEL_OBJ"
      echo "=== free after that: $(df -BG --output=avail /out | tail -n 1)"
    fi
    if [ "${avail:-999}" -lt 4 ]; then
      echo "=== under 4G free on the out/ volume, stopping the build so this log survives"
      df -h /out /android
      du -sh "$OUT_DIR" 2>/dev/null || true
      pkill -f soong_ui || true
      pkill -f ninja || true
    fi
  done ) &
BUILD_WATCH=$!

build_rc=0
m bacon -j8 > /artifacts/build.log 2>&1 || build_rc=$?
kill "$BUILD_WATCH" 2>/dev/null || true
if [ "$build_rc" -ne 0 ]; then
  echo "=== m bacon exited $build_rc"
  df -h /android
  du -sh "$OUT_DIR" 2>/dev/null || true
  exit "$build_rc"
fi

stage "collect the ROM"
PROD=$OUT_DIR/target/product/RMX2020
ls -lh "$PROD" 2>/dev/null | head -n 40 || true
cp -v "$PROD"/lineage-*.zip /artifacts/ || true
for i in boot.img recovery.img dtbo.img; do cp -v "$PROD/$i" /artifacts/ 2>/dev/null || true; done
ls -lh /artifacts
df -h /android /out
echo "=== build finished cleanly" >&3
