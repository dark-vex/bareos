#!/usr/bin/env bash
set -euo pipefail

BAREOS_BRANCH="${BAREOS_BRANCH:?BAREOS_BRANCH env var required (e.g. bareos-23)}"
BAREOS_REF="${BAREOS_REF:-${BAREOS_BRANCH}}"
UBUNTU_CODENAME="${UBUNTU_CODENAME:?UBUNTU_CODENAME env var required (e.g. jammy)}"
ARTIFACTS_DIR="/artifacts/${BAREOS_BRANCH}/${UBUNTU_CODENAME}"

echo "==> Cloning ${BAREOS_REF} ..."
git clone --depth 1 --branch "${BAREOS_REF}" \
    https://github.com/bareos/bareos.git /src

cd /src

if [ ! -f debian/changelog ]; then
    if [[ "${BAREOS_REF}" =~ ^Release/([0-9]+[.][0-9]+[.][0-9]+.*)$ ]]; then
        VERSION="${BASH_REMATCH[1]}+localsrc"
    else
        VERSION="${BAREOS_BRANCH#bareos-}.0.0+localsrc"
    fi
    echo "==> Generating debian/changelog (${VERSION}) ..."
    DEBEMAIL="builder@localhost" DEBFULLNAME="Local Builder" \
        dch --create --empty \
            --package bareos \
            --newversion "${VERSION}" \
            --distribution "${UBUNTU_CODENAME}" \
            "Local build from source ref ${BAREOS_REF}"
fi

echo "==> Installing build dependencies ..."
apt-get update -qq

case "${BAREOS_BRANCH}" in
    bareos-23)
        echo "==> Installing Qt5 Widgets for tray-monitor (v23) ..."
        apt-get install -qq -y --no-install-recommends \
            qtbase5-dev qttools5-dev qtbase5-dev-tools libqt5widgets5
        ;;
    bareos-24|bareos-25)
        echo "==> Installing Qt5 + gRPC + CPM-satisfying system packages (v24/v25) ..."
        apt-get install -qq -y --no-install-recommends \
            qtbase5-dev qttools5-dev qtbase5-dev-tools libqt5widgets5 \
            libcli11-dev libfmt-dev libmsgsl-dev \
            libutfcpp-dev libxxhash-dev libgtest-dev libgmock-dev \
            libprotobuf-dev protobuf-compiler protobuf-compiler-grpc \
            libgrpc++-dev libgrpc-dev \
            libtirpc-dev libnsl-dev

        echo "==> Stubbing pg_ctl (systemtests CMakeLists requires it; tests not run) ..."
        printf '#!/bin/sh\n' > /usr/local/bin/pg_ctl && chmod +x /usr/local/bin/pg_ctl

        echo "==> Building tl-expected from source (no noble package) ..."
        git clone --depth 1 --branch v1.1.0 \
            https://github.com/TartanLlama/expected.git /tmp/tl-expected
        cmake -S /tmp/tl-expected -B /tmp/tl-expected/build \
            -DCMAKE_INSTALL_PREFIX=/usr -DEXPECTED_BUILD_TESTS=OFF
        cmake --install /tmp/tl-expected/build
        rm -rf /tmp/tl-expected
        ;;
esac

mk-build-deps \
    --install \
    --remove \
    --tool "apt-get -qq -y --no-install-recommends -o Debug::pkgProblemResolver=yes" \
    debian/control
rm -f /src/bareos-build-deps_*.deb

# Bareos 25+ ships a Vue webui whose install step requires a built dist (npm/vite,
# not available on noble). We only publish the classic PHP webui. The install step
# accepts a prebuilt webui-vue/dist only when the tree has no .git, so stub the
# dist and drop the clone's git metadata.
if [ -d webui-vue ]; then
    echo "==> Stubbing webui-vue dist (Vue webui package is not used) ..."
    mkdir -p webui-vue/dist
    echo '<!doctype html>' > webui-vue/dist/index.html
    rm -rf .git
fi

echo "==> Building packages (nocheck nodoc) ..."
DEB_BUILD_OPTIONS="nocheck nodoc parallel=$(nproc)" \
    dpkg-buildpackage -us -uc -b

echo "==> Collecting artifacts ..."
mkdir -p "${ARTIFACTS_DIR}"
find / -maxdepth 1 -name "bareos*.deb" -exec cp {} "${ARTIFACTS_DIR}/" \;

echo "==> Done. Produced packages:"
ls -lh "${ARTIFACTS_DIR}/"
