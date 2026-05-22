ARG BASE_IMAGE="ghcr.io/ublue-os/bazzite-deck:stable"
FROM ${BASE_IMAGE}

SHELL ["/bin/bash", "-euxo", "pipefail", "-c"]

ARG BA_PATCH_REF=""
ARG BA_PATCH_REPO_RAW="https://raw.githubusercontent.com/bazzite-org/kernel-bazzite"

RUN mkdir -p /tmp/work

# Detect installed kernel from RPM metadata
RUN KERNEL_PKG=$(rpm -q --qf '%{NAME}\n' kernel-core | head -n1) && \
    KERNEL_VER=$(rpm -q --qf '%{VERSION}\n' "${KERNEL_PKG}") && \
    KERNEL_REL=$(rpm -q --qf '%{RELEASE}\n' "${KERNEL_PKG}") && \
    KERNEL_ARCH=$(rpm -q --qf '%{ARCH}\n' "${KERNEL_PKG}") && \
    if [[ "${KERNEL_REL}" == *ogc* ]]; then \
      KERNEL_FLAVOR="ogc"; \
      FLAVOR_RELEASE=$(echo "${KERNEL_REL}" | sed -E 's/\.[0-9]+\.fc[0-9]+.*$//'); \
    elif [[ "${KERNEL_REL}" == *ba* ]]; then \
      KERNEL_FLAVOR="ba"; \
      FLAVOR_RELEASE=$(echo "${KERNEL_REL}" | sed -E 's/\.[0-9]+\.fc[0-9]+.*$//'); \
    else \
      echo "Unsupported kernel flavor in release: ${KERNEL_REL}" >&2; exit 1; \
    fi && \
    KERNEL_TAG="v${KERNEL_VER}-${FLAVOR_RELEASE}" && \
    KERNEL_UNAME="${KERNEL_VER}-${KERNEL_REL}.${KERNEL_ARCH}" && \
    echo "${KERNEL_FLAVOR}" > /tmp/work/kernel_flavor && \
    echo "${KERNEL_TAG}" > /tmp/work/kernel_tag && \
    echo "${KERNEL_UNAME}" > /tmp/work/kernel_uname

# Build deps + kernel-devel for matching Module.symvers/build tree
RUN dnf install -y \
      patch \
      clang lld llvm \
      dwarves &&\
    dnf clean all

# Get versions
RUN KERNEL_TAG=$(cat /tmp/work/kernel_tag) && \
    KERNEL_FLAVOR=$(cat /tmp/work/kernel_flavor) && \
    FLAVOR_VERSION="${KERNEL_TAG#v}" && \
    KERNEL_VERSION="${FLAVOR_VERSION%-${KERNEL_FLAVOR}*}" && \
    MAJOR_VERSION="${KERNEL_VERSION%%.*}.x" && \
    BASE_KVER="${KERNEL_VERSION%.*}" && \
    STABLE_KVER="${KERNEL_VERSION##*.}" && \
    if [ "${STABLE_KVER}" = "0" ]; then \
      TAR_KVER="${BASE_KVER}"; \
    else \
      TAR_KVER="${KERNEL_VERSION}"; \
    fi && \
    printf '%s\n' \
      "KERNEL_FLAVOR=${KERNEL_FLAVOR}" \
      "FLAVOR_VERSION=${FLAVOR_VERSION}" \
      "KERNEL_VERSION=${KERNEL_VERSION}" \
      "MAJOR_VERSION=${MAJOR_VERSION}" \
      "BASE_KVER=${BASE_KVER}" \
      "STABLE_KVER=${STABLE_KVER}" \
      "TAR_KVER=${TAR_KVER}" \
      > /tmp/work/kernel_vars

# Fetch source and apply flavor patch(es)
RUN KERNEL_TAG=$(cat /tmp/work/kernel_tag) && \
    source /tmp/work/kernel_vars && \
    LINUX_SRC="/tmp/work/linux-src" && \
    cd /tmp/work && \
    wget https://cdn.kernel.org/pub/linux/kernel/v${MAJOR_VERSION}/linux-${TAR_KVER}.tar.xz && \
    wget https://cdn.kernel.org/pub/linux/kernel/v${MAJOR_VERSION}/linux-${TAR_KVER}.tar.sign && \
    wget https://raw.githubusercontent.com/duggasco/bc250-40cu-unlock/refs/heads/main/patch/bc250-40cu-amdgpu.patch &&  \
    tar -xf linux-${TAR_KVER}.tar.xz && \
    mv linux-${TAR_KVER} "${LINUX_SRC}" && \
    echo "${LINUX_SRC}" > /tmp/work/linux_src_path && \
    cd "${LINUX_SRC}" && \
    if [[ "${KERNEL_FLAVOR}" == "ogc" ]]; then \
      wget "https://github.com/OpenGamingCollective/linux/releases/download/v${FLAVOR_VERSION}/monolithic.patch" -O /tmp/work/flavor.patch && \
      patch -Np1 < /tmp/work/flavor.patch; \
    elif [[ "${KERNEL_FLAVOR}" == "ba" ]]; then \
      BA_REF="${BA_PATCH_REF:-${FLAVOR_VERSION%%.fc*}}"; \
      echo "Using kernel-bazzite patch ref: ${BA_REF}"; \
      if ! wget -q --spider "${BA_PATCH_REPO_RAW}/${BA_REF}/patch-1-redhat.patch"; then \
        echo "No matching kernel-bazzite patch ref found: ${BA_REF}" >&2; \
        echo "Pass --build-arg BA_PATCH_REF=<valid kernel-bazzite tag/branch> to override" >&2; \
        exit 1; \
      fi; \
      for p in patch-1-redhat.patch patch-2-handheld.patch patch-3-akmods.patch patch-4-amdgpu-vrr-whitelist.patch; do \
        wget "${BA_PATCH_REPO_RAW}/${BA_REF}/${p}" -O "/tmp/work/${p}"; \
        if [[ "$(wc -l < "/tmp/work/${p}")" -gt 9 ]]; then \
          patch -Np1 < "/tmp/work/${p}"; \
        else \
          echo "Skipping empty BA patch: ${p}"; \
        fi; \
      done; \
    fi && \
    patch -Np1 < /tmp/work/bc250-40cu-amdgpu.patch

   

# Copy matching config into source tree only to keep generated headers/options aligned
RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    LINUX_SRC=$(cat /tmp/work/linux_src_path) && \
    test -d "${LINUX_SRC}" && \
    if [[ -f "/usr/lib/modules/${KERNEL_UNAME}/build/.config" ]]; then \
      cp "/usr/lib/modules/${KERNEL_UNAME}/build/.config" "${LINUX_SRC}/.config"; \
    else \
      echo "Kernel config not found for ${KERNEL_UNAME}" >&2; exit 1; \
    fi

# Copy Module.symvers from kernel-devel into patched source tree for binary compatibility
RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    LINUX_SRC=$(cat /tmp/work/linux_src_path) && \
    KBUILD="/usr/src/kernels/${KERNEL_UNAME}" && \
    test -f "${KBUILD}/Module.symvers" && \
    cp "${KBUILD}/Module.symvers" "${LINUX_SRC}/"

# BA patches expect downstream kernel files that are not present in the vanilla tarball.
# Fetch Makefile.rhelver from the same kernel-bazzite tag as the patch set.
RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    KERNEL_FLAVOR=$(cat /tmp/work/kernel_flavor) && \
    LINUX_SRC=$(cat /tmp/work/linux_src_path) && \
    if [[ "${KERNEL_FLAVOR}" == "ba" ]]; then \
      source /tmp/work/kernel_vars && \
      BA_REF="${BA_PATCH_REF:-${FLAVOR_VERSION%%.fc*}}"; \
      if [[ -f "${LINUX_SRC}/drivers/custom/Kconfig" ]]; then \
        sed -i '/^[[:space:]]*source[[:space:]]\+"drivers\/custom\//d' "${LINUX_SRC}/drivers/custom/Kconfig"; \
      fi; \
      wget "${BA_PATCH_REPO_RAW}/${BA_REF}/Makefile.rhelver" -O "${LINUX_SRC}/Makefile.rhelver"; \
    fi

# Disable custom drivers in kernel config (BA patches reference out-of-tree modules not present)
RUN LINUX_SRC=$(cat /tmp/work/linux_src_path) && \
    sed -i '/^CONFIG_DRIVERS_CUSTOM=/d; /^# CONFIG_DRIVERS_CUSTOM/d' "${LINUX_SRC}/.config" && \
    echo "# CONFIG_DRIVERS_CUSTOM is not set" >> "${LINUX_SRC}/.config"

# Build amdgpu from full patched tree using in-tree module path
RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    LINUX_SRC=$(cat /tmp/work/linux_src_path) && \
    test -d "${LINUX_SRC}" && test -f "${LINUX_SRC}/.config" && \
    cd "${LINUX_SRC}" && \
    if grep -q "CONFIG_CC_IS_CLANG=y" ".config"; then \
      echo "Building with clang/LLVM"; \
      env CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 \
      make -j"$(nproc)" modules_prepare; \
      env CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 \
      make M=drivers/gpu/drm/amd/amdgpu -j"$(nproc)" modules modules_install; \
    else \
      echo "Building with GCC"; \
      make -j"$(nproc)" modules_prepare; \
      make M=drivers/gpu/drm/amd/amdgpu -j"$(nproc)" modules modules_install; \
    fi

# Setup COPR and install SMU governor package (bazzite-style dnf5 copr flow)
RUN dnf5 -y copr enable filippor/bazzite && \
    dnf5 -y config-manager setopt copr:copr.fedorainfracloud.org:filippor:bazzite.priority=98 && \
    dnf5 -y install cyan-skillfish-governor-smu && \
    dnf5 clean all


RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    /usr/bin/dracut --no-hostonly --kver "${KERNEL_UNAME}" --reproducible --zstd \
      -v --add ostree --add fido2 -f "/usr/lib/modules/${KERNEL_UNAME}/initramfs.img" && \
    chmod 0600 "/usr/lib/modules/${KERNEL_UNAME}/initramfs.img"



RUN dnf remove -y \
      patch \
      clang lld llvm \
      dwarves  && \
    dnf clean all && \
    rm -rf /tmp/work /var/cache/dnf
RUN rm -rf \
      /run/dnf \
      /tmp/.wget-hpkp_lck_0 \
      /tmp/.wget-hsts_lck_0 \
      /var/cache/ldconfig/aux-cache \
      /var/cache/libdnf5 \
      /var/lib/dnf \
      /var/log/dnf5.log
RUN if command -v bootc >/dev/null; then \
      bootc container lint; \
    else \
      echo "Skipping bootc container lint: bootc is not present in the base image"; \
    fi
