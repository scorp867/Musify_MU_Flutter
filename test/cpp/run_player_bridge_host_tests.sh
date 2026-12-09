#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CPP_SRC="${REPO_ROOT}/android/app/src/main/cpp"

AE_DIR=""
NC_DIR=""
RUN_RELEASE=1
RUN_ASAN=1
RUN_TSAN=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ae-dir=*) AE_DIR="${1#*=}" ;;
    --nc-dir=*) NC_DIR="${1#*=}" ;;
    --no-release) RUN_RELEASE=0 ;;
    --no-asan) RUN_ASAN=0 ;;
    --no-tsan) RUN_TSAN=0 ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

WORK="$(mktemp -d /tmp/player_bridge_host_tests.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

TCPP="${WORK}/cpp"
OBJS="${WORK}/objs"
mkdir -p "$TCPP" "$OBJS"
cp -a "$CPP_SRC/." "$TCPP/"
cp -a "$CPP_SRC/." "${WORK}/cpp_range/"

# Overlay contract headers (or real peer headers if provided via --ae-dir / --nc-dir).
if [[ -n "$AE_DIR" ]]; then
  cp -f "${AE_DIR}/DataSource.h" "${TCPP}/DataSource.h"
else
  cp -f "${SCRIPT_DIR}/contract_inc/DataSource.h" "${TCPP}/DataSource.h"
fi

if [[ -n "$NC_DIR" ]]; then
  for f in cache/DiskCache.h content_delivery/HeadFileManager.h content_delivery/StorageResolveClient.h \
           network/HttpRangeStreamCache.h network/NativeHttpClient.h network/NativeTrafficController.h \
           streamer/FileStreamerImpl.h streamer/IAudioQualityPolicy.h; do
    cp -f "${NC_DIR}/${f}" "${TCPP}/${f}"
  done
else
  for f in cache/DiskCache.h content_delivery/HeadFileManager.h content_delivery/StorageResolveClient.h \
           network/HttpRangeStreamCache.h network/NativeHttpClient.h network/NativeTrafficController.h \
           streamer/FileStreamerImpl.h streamer/IAudioQualityPolicy.h; do
    cp -f "${SCRIPT_DIR}/contract_inc/${f}" "${TCPP}/${f}"
  done
fi

# Always overlay our deterministic controllable AudioEngine mock header for unit tests.
cp -f "${SCRIPT_DIR}/contract_inc/AudioEngine.h" "${TCPP}/AudioEngine.h"

SRCS=(
  "${TCPP}/rendering/RoutingTrackPlayer.cpp"
  "${TCPP}/rendering/CoreAudioTrackPlayer.cpp"
  "${TCPP}/rendering/AudioTrackPlayer.cpp"
  "${TCPP}/player/ContextPlayerImpl.cpp"
  "${TCPP}/ContextProcessor.cpp"
  "${TCPP}/rendering/CosmosTrackPlayer.cpp"
  "${TCPP}/rendering/UnplayableTrackPlayer.cpp"
  "${TCPP}/player/ContextResolveClient.cpp"
  "${TCPP}/metadata/TrackInfoProvider.cpp"
  "${TCPP}/streamer/UserAudioQualityPolicy.cpp"
  "${SCRIPT_DIR}/mock_deps.cpp"
  "${SCRIPT_DIR}/player_bridge_host_tests.cpp"
)

OFFLINE_SRCS=(
  "${TCPP}/cache/DiskCache.cpp"
  "${TCPP}/metadata/TrackInfoProvider.cpp"
  "${TCPP}/streamer/UserAudioQualityPolicy.cpp"
  "${TCPP}/streamer/FileStreamerImpl.cpp"
  "${TCPP}/offline/OfflineDownloadManager.cpp"
  "${SCRIPT_DIR}/mock_deps.cpp"
  "${SCRIPT_DIR}/player_bridge_host_tests.cpp"
)

RANGE_CPP="${WORK}/cpp_range"
RANGE_SRCS=(
  "${RANGE_CPP}/network/HttpRangeStreamCache.cpp"
  "${RANGE_CPP}/cache/DiskCache.cpp"
  "${SCRIPT_DIR}/range_cache_host_tests.cpp"
)

JOBS="$(nproc 2>/dev/null || echo 4)"
if [[ "$JOBS" -gt 6 ]]; then JOBS=6; fi

build_and_run() {
  local tag="$1"
  local flags="$2"
  local run_prefix="$3"
  local odir="${OBJS}/${tag}"
  local odir_off="${OBJS}/${tag}_offline"
  local odir_range="${OBJS}/${tag}_range"
  mkdir -p "$odir" "$odir_off" "$odir_range"
  export PB_CXXFLAGS="-std=c++20 ${flags} -Wall -Wextra -Werror -fno-exceptions -pthread -I${SCRIPT_DIR}/contract_sys -I${SCRIPT_DIR} -I${TCPP}"
  echo "=== Building ${tag} (-j${JOBS}) ==="
  for s in "${SRCS[@]}"; do
    printf '%s\0%s/%s.o\0' "$s" "$odir" "$(basename "$s")"
  done | xargs -0 -n2 -P"$JOBS" bash -c 'g++ $PB_CXXFLAGS -c "$1" -o "$2"' _
  g++ -std=c++20 ${flags} -pthread "${odir}"/*.o -o "${WORK}/tests_${tag}"
  echo "=== Running ${tag} ==="
  eval "${run_prefix} \"${WORK}/tests_${tag}\""

  export PB_OFFLINE_CXXFLAGS="${PB_CXXFLAGS} -DMUSIFY_OFFLINE_ENGINE_HOST_TEST=1"
  echo "=== Building ${tag}_offline (-j${JOBS}) ==="
  for s in "${OFFLINE_SRCS[@]}"; do
    printf '%s\0%s/%s.o\0' "$s" "$odir_off" "$(basename "$s")"
  done | xargs -0 -n2 -P"$JOBS" bash -c 'g++ $PB_OFFLINE_CXXFLAGS -c "$1" -o "$2"' _
  g++ -std=c++20 ${flags} -pthread "${odir_off}"/*.o -o "${WORK}/offline_tests_${tag}"
  echo "=== Running ${tag}_offline ==="
  eval "${run_prefix} \"${WORK}/offline_tests_${tag}\""

  export PB_RANGE_CXXFLAGS="-std=c++20 ${flags} -Wall -Wextra -Werror -fno-exceptions -pthread -I${SCRIPT_DIR}/contract_sys -I${RANGE_CPP}"
  echo "=== Building ${tag}_range (-j${JOBS}) ==="
  for s in "${RANGE_SRCS[@]}"; do
    printf '%s\0%s/%s.o\0' "$s" "$odir_range" "$(basename "$s")"
  done | xargs -0 -n2 -P"$JOBS" bash -c 'g++ $PB_RANGE_CXXFLAGS -c "$1" -o "$2"' _
  g++ -std=c++20 ${flags} -pthread "${odir_range}"/*.o -o "${WORK}/range_tests_${tag}"
  echo "=== Running ${tag}_range ==="
  eval "${run_prefix} \"${WORK}/range_tests_${tag}\""
}

if [[ "$RUN_RELEASE" -eq 1 ]]; then
  build_and_run "release" "-O3 -fvisibility=hidden" ""
fi
if [[ "$RUN_ASAN" -eq 1 ]]; then
  build_and_run "asan" "-O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all" "ASAN_OPTIONS=detect_leaks=1 UBSAN_OPTIONS=print_stacktrace=1"
fi
if [[ "$RUN_TSAN" -eq 1 ]]; then
  TSAN_RUN=""
  if command -v setarch >/dev/null 2>&1; then
    TSAN_RUN="setarch $(uname -m) -R"
  fi
  build_and_run "tsan" "-O1 -g -fno-omit-frame-pointer -fsanitize=thread" "$TSAN_RUN"
fi

echo "PLAYER_BRIDGE_HOST_TESTS_COMPLETE"
