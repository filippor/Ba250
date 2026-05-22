FROM ghcr.io/ublue-os/bazzite:stable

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

# Get versions    
RUN KERNEL_TAG=$(cat /tmp/work/kernel_tag) && \
    OGC_VERSION="${OGC_VERSION:-${KERNEL_TAG#v}}" && \
    KERNEL_VERSION="${OGC_VERSION%-ogc*}" && \
    MAJOR_VERSION="${KERNEL_VERSION%%.*}.x" && \
    OGC_REV="${OGC_VERSION##*-ogc}" && \
    BASE_KVER="${KERNEL_VERSION%.*}" && \
    STABLE_KVER="${KERNEL_VERSION##*.}" && \
    if [ "${STABLE_KVER}" = "0" ]; then \
      TAR_KVER="${BASE_KVER}"; \
    else \
      TAR_KVER="${KERNEL_VERSION}"; \
    fi && \
    printf '%s\n' \
      "OGC_VERSION=${OGC_VERSION}" \
      "KERNEL_VERSION=${KERNEL_VERSION}" \
      "MAJOR_VERSION=${MAJOR_VERSION}" \
      "OGC_REV=${OGC_REV}" \
      "BASE_KVER=${BASE_KVER}" \
      "STABLE_KVER=${STABLE_KVER}" \
      "TAR_KVER=${TAR_KVER}" \
      > /tmp/work/ogc_vars

# Fetch OGC source matching installed kernel
RUN KERNEL_TAG=$(cat /tmp/work/kernel_tag) && \
    source /tmp/work/ogc_vars && \
    LINUX_SRC="/tmp/work/linux-src" && \
    cd /tmp/work && \
    wget https://cdn.kernel.org/pub/linux/kernel/v${MAJOR_VERSION}/linux-${TAR_KVER}.tar.xz && \
    wget https://cdn.kernel.org/pub/linux/kernel/v${MAJOR_VERSION}/linux-${TAR_KVER}.tar.sign && \
    wget https://github.com/OpenGamingCollective/linux/releases/download/v${OGC_VERSION}/monolithic.patch && \
    wget https://github.com/OpenGamingCollective/linux/releases/download/v${OGC_VERSION}/monolithic.patch.sig && \
    wget https://raw.githubusercontent.com/duggasco/bc250-40cu-unlock/refs/heads/main/patch/bc250-40cu-amdgpu.patch &&  \
    tar -xf linux-${TAR_KVER}.tar.xz && \
    mv linux-${TAR_KVER} "${LINUX_SRC}" && \
    echo "${LINUX_SRC}" > /tmp/work/linux_src_path && \
    cd "${LINUX_SRC}" && \
    patch -Np1 < ../monolithic.patch && \
    patch -Np1 < ../bc250-40cu-amdgpu.patch

   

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
# # Replace agmdgpu module, preserving original compression format
# RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
#     MODULE_DIR="/usr/lib/modules/${KERNEL_UNAME}/kernel/drivers/gpu/drm/amd/amdgpu" && \
#     OEM_BASE="${MODULE_DIR}/amdgpu.ko" && \
#     SRC_KO="/tmp/work/linux-src/drivers/gpu/drm/amd/amdgpu/amdgpu.ko" && \
#     mkdir -p "${MODULE_DIR}" && \
#     test -f "${SRC_KO}" && \
#     if [[ -f "${OEM_BASE}.xz" ]]; then \
#       xz -f "${SRC_KO}" && install -D -m 0644 "${SRC_KO}.xz" "${OEM_BASE}.xz"; \
#     elif [[ -f "${OEM_BASE}.zst" ]]; then \
#       zstd -f "${SRC_KO}" -o "${SRC_KO}.zst" && install -D -m 0644 "${SRC_KO}.zst" "${OEM_BASE}.zst"; \
#     else \
#       install -D -m 0644 "${SRC_KO}" "${OEM_BASE}"; \
#     fi && \
#     depmod -a "${KERNEL_UNAME}"

RUN KERNEL_UNAME=$(cat /tmp/work/kernel_uname) && \
    /usr/bin/dracut --no-hostonly --kver "${KERNEL_UNAME}" --reproducible --zstd \
      -v --add ostree --add fido2 -f "/usr/lib/modules/${KERNEL_UNAME}/initramfs.img" && \
    chmod 0600 "/usr/lib/modules/${KERNEL_UNAME}/initramfs.img"

RUN dnf remove -y \
      kernel-devel \
  unzip patch zstd xz \
      clang lld llvm \
      gcc make bc bison flex \
      elfutils-libelf-devel openssl-devel \
      dwarves perl rsync && \
    dnf clean all && \
    rm -rf /tmp/work /var/cache/dnf

RUN command -v ostree >/dev/null || (dnf install -y ostree && dnf clean all)

RUN ostree container commit
