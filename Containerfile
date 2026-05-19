ARG BASE_IMAGE=ghcr.io/ublue-os/bazzite:stable
FROM ${BASE_IMAGE}

SHELL ["/bin/bash", "-euxo", "pipefail", "-c"]

RUN mkdir -p /tmp/work

# Detect installed kernel from RPM metadata
RUN KERNEL_PKG=$(rpm -q --qf '%{NAME}\n' kernel-core | head -n1) && \
    KERNEL_VER=$(rpm -q --qf '%{VERSION}\n' "${KERNEL_PKG}") && \
    KERNEL_REL=$(rpm -q --qf '%{RELEASE}\n' "${KERNEL_PKG}") && \
    KERNEL_ARCH=$(rpm -q --qf '%{ARCH}\n' "${KERNEL_PKG}") && \
    OGC_RELEASE=$(echo "${KERNEL_REL}" | sed -E 's/\.[0-9]+\.fc[0-9]+.*$//') && \
    KERNEL_TAG="v${KERNEL_VER}-${OGC_RELEASE}" && \
    KERNEL_UNAME="${KERNEL_VER}-${KERNEL_REL}.${KERNEL_ARCH}" && \
    echo "${KERNEL_TAG}" > /tmp/work/kernel_tag && \
    echo "${KERNEL_UNAME}" > /tmp/work/kernel_uname

# Build deps + kernel-devel for matching Module.symvers/build tree
RUN dnf install -y \
      curl unzip patch zstd xz \
      clang lld llvm \
      gcc make bc bison flex \
      elfutils-libelf-devel openssl openssl-devel \
      dwarves perl rsync findutils cpio \
      python3 dracut kmod && \
    dnf clean all

# Fetch OGC source matching installed kernel
RUN KERNEL_TAG=$(cat /tmp/work/kernel_tag) && \
    curl -L -o /tmp/work/linux.zip \
      "https://github.com/OpenGamingCollective/linux/archive/refs/tags/${KERNEL_TAG}.zip" && \
    unzip /tmp/work/linux.zip -d /tmp/work && \
    mv /tmp/work/linux-* /tmp/work/linux-src

# Local patch from build context
COPY enable_40_cu.patch /tmp/work/bc250-40cu-amdgpu.patch

RUN patch -d /tmp/work/linux-src -p1 < /tmp/work/bc250-40cu-amdgpu.patch

# Copy matching config into source tree only to keep generated headers/options aligned
RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    if [[ -f "/usr/src/kernels/${KERNEL_UNAME}/.config" ]]; then \
      cp "/usr/src/kernels/${KERNEL_UNAME}/.config" /tmp/work/linux-src/.config; \
    elif [[ -f "/usr/lib/modules/${KERNEL_UNAME}/build/.config" ]]; then \
      cp "/usr/lib/modules/${KERNEL_UNAME}/build/.config" /tmp/work/linux-src/.config; \
    else \
      echo "Kernel config not found for ${KERNEL_UNAME}" >&2; exit 1; \
    fi

# Build only amdgpu against installed kernel-devel tree
RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    KBUILD="/usr/src/kernels/${KERNEL_UNAME}" && \
    MODSRC="/tmp/work/linux-src/drivers/gpu/drm/amd/amdgpu" && \
    test -d "${KBUILD}" && test -f "${KBUILD}/Module.symvers" && \
    if grep -q "CONFIG_CC_IS_CLANG=y" "${KBUILD}/.config"; then \
      echo "Building with clang/LLVM"; \
      env CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 \
        make -C "${KBUILD}" M="${MODSRC}" -j"$(nproc)" modules; \
    else \
      echo "Building with GCC"; \
      make -C "${KBUILD}" M="${MODSRC}" -j"$(nproc)" modules; \
    fi
# Replace amdgpu module, preserving original compression format
RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    MODULE_DIR="/usr/lib/modules/${KERNEL_UNAME}/kernel/drivers/gpu/drm/amd/amdgpu" && \
    OEM_BASE="${MODULE_DIR}/amdgpu.ko" && \
    SRC_KO="/tmp/work/linux-src/drivers/gpu/drm/amd/amdgpu/amdgpu.ko" && \
    mkdir -p "${MODULE_DIR}" && \
    test -f "${SRC_KO}" && \
    if [[ -f "${OEM_BASE}.xz" ]]; then \
      xz -f "${SRC_KO}" && install -D -m 0644 "${SRC_KO}.xz" "${OEM_BASE}.xz"; \
    elif [[ -f "${OEM_BASE}.zst" ]]; then \
      zstd -f "${SRC_KO}" -o "${SRC_KO}.zst" && install -D -m 0644 "${SRC_KO}.zst" "${OEM_BASE}.zst"; \
    else \
      install -D -m 0644 "${SRC_KO}" "${OEM_BASE}"; \
    fi && \
    depmod -a "${KERNEL_UNAME}"

RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    dracut --force --kver "${KERNEL_UNAME}"

RUN dnf remove -y \
      kernel-devel \
      curl unzip patch zstd xz \
      clang lld llvm \
      gcc make bc bison flex \
      elfutils-libelf-devel openssl-devel \
      dwarves perl rsync && \
    dnf clean all && \
    rm -rf /tmp/work /var/cache/dnf

RUN ostree container commit
