#!/bin/bash

set -exu

VERSION=$1
OS=linux
TIMESTAMP="$(date +%Y%m%d)"
AOT_BUILD_NEEDED=1
MONO_BUILD_NEEDED=0
WASM_BUILD_NEEDED=1
ILSPYCMD_VERSION="latest"
CORELIB_ARCHITECTURES=("x86" "x64" "arm" "arm64" "loongarch64" "riscv64")
NATIVEAOT_ARCHITECTURES=("x64" "arm" "arm64" "loongarch64" "riscv64")
WASM_OSS=("browser" "wasi")
ALL_JITS_SUBSET="Clr.AllJitsCommunity"

# Older release tags pin packages that NuGet advisories published since then flag as vulnerable, and the runtime build
# treats NuGet audit warnings as errors. These builds only produce CE's compiler artifacts, so skip the audit.
export NuGetAudit=false

if echo "${VERSION}" | grep -q 'trunk'; then
    VERSION=trunk-"$TIMESTAMP"
    BRANCH=main
    VERSION_WITHOUT_V="${VERSION}"
    ILSPYCMD_VERSION="preview"
else
    BRANCH="${VERSION}"
    VERSION_WITHOUT_V="${VERSION:1}"
    MAJOR_VERSION="${VERSION_WITHOUT_V%%.*}"
    if [[ "${MAJOR_VERSION}" -lt 10 ]]; then
        ALL_JITS_SUBSET="Clr.AllJits"
        CORELIB_ARCHITECTURES=("x86" "x64" "arm" "arm64")
        NATIVEAOT_ARCHITECTURES=("x64")
    fi
    if [[ "${MAJOR_VERSION}" -lt 12 ]]; then
        MONO_BUILD_NEEDED=1
        WASM_BUILD_NEEDED=0
    fi
    # ilspycmd 11.2+ needs a .NET 10 SDK to install, and 10.x targets net10.0; 9.1 is the last that runs on .NET 8/9.
    if [[ "${MAJOR_VERSION}" -lt 10 ]]; then ILSPYCMD_VERSION="9.1.0.7988"; fi
    if [[ "${MAJOR_VERSION}" -lt 8 ]]; then
        OS=Linux
        ILSPYCMD_VERSION="8.2.0.7535"
    fi
    if [[ "${MAJOR_VERSION}" -lt 7 ]]; then AOT_BUILD_NEEDED=0; fi
fi

URL=https://github.com/dotnet/runtime.git

FULLNAME=dotnet-${VERSION}.tar.xz
OUTPUT=$2/${FULLNAME}

DOTNET_REVISION=$(git ls-remote --heads ${URL} refs/heads/"${BRANCH}" | cut -f 1)
REVISION="dotnet-${DOTNET_REVISION}"
LAST_REVISION="${3:-}"

echo "ce-build-revision:${REVISION}"
echo "ce-build-output:${OUTPUT}"

if [[ "${REVISION}" == "${LAST_REVISION}" ]]; then
    echo "ce-build-status:SKIPPED"
    exit
fi

DIR=$(pwd)/dotnet/runtime

git clone --depth 1 -b "${BRANCH}" ${URL} "${DIR}"
cd "${DIR}"

commit="$(git rev-parse HEAD)"
echo "HEAD is at: $commit"

CORE_ROOT="$(pwd)"/artifacts/tests/coreclr/"${OS}".x64.Release/Tests/Core_Root
CORE_ROOT_MONO="$(pwd)"/artifacts/tests/mono/"${OS}".x64.Release/Tests/Core_Root

# Build everything in Release mode
if [[ "$AOT_BUILD_NEEDED" -eq 1 ]]; then
    ./build.sh Clr+$ALL_JITS_SUBSET+Clr.Aot+Libs$([ "$MONO_BUILD_NEEDED" -eq 1 ] && echo "+Mono") -c Release --ninja -ci -p:OfficialBuildId="$TIMESTAMP"-99
else
    ./build.sh Clr+$ALL_JITS_SUBSET+Libs$([ "$MONO_BUILD_NEEDED" -eq 1 ] && echo "+Mono") -c Release --ninja -ci -p:OfficialBuildId="$TIMESTAMP"-99
fi

# Build Checked JIT compilers (only Checked JITs are able to filter assembly for printing codegen)
./build.sh $ALL_JITS_SUBSET -c Checked --ninja

cd src/tests

# Generate CORE_ROOT for Release
./build.sh Release generatelayoutonly
cd ../..

echo "${VERSION_WITHOUT_V}+${commit}" > "${CORE_ROOT}"/version.txt

# Copy Checked JITs to CORE_ROOT
cp artifacts/bin/coreclr/"${OS}".x64.Checked/libclrjit*.so "${CORE_ROOT}"
cp artifacts/bin/coreclr/"${OS}".x64.Checked/libclrjit*.so "${CORE_ROOT}"/crossgen2
if [ -d "${CORE_ROOT}"/ilc-published ]; then
    cp artifacts/bin/coreclr/"${OS}".x64.Checked/libclrjit*.so "${CORE_ROOT}"/ilc-published
fi

if [[ "$MONO_BUILD_NEEDED" -eq 1 ]]; then
    # Copy mono to CORE_ROOT_MONO
    mkdir -p "${CORE_ROOT_MONO}"
    cp -r "${CORE_ROOT}"/* "${CORE_ROOT_MONO}"
    cp -r artifacts/bin/mono/"${OS}".x64.Release/* "${CORE_ROOT_MONO}"

    # Move CORE_ROOT_MONO to CORE_ROOT/mono
    mv "${CORE_ROOT_MONO}" "${CORE_ROOT}"/mono
fi

# Build CoreLib for each architecture
mkdir -p "${CORE_ROOT}"/corelib

for ARCH in "${CORELIB_ARCHITECTURES[@]}"; do
    cd "${DIR}"
    ./build.sh -s clr.corelib -arch "$ARCH" -c Release
    mkdir -p "${CORE_ROOT}"/corelib/"$ARCH"
    cp -r artifacts/bin/coreclr/"${OS}"."$ARCH".Release/IL/* "${CORE_ROOT}"/corelib/"$ARCH"
done

if [[ "$WASM_BUILD_NEEDED" -eq 1 ]]; then
    # Build WebAssembly CoreLib for each target OS
    for WASM_OS in "${WASM_OSS[@]}"; do
        cd "${DIR}"
        ./build.sh -s clr.corelib -arch wasm -os "$WASM_OS" -c Release --ninja
        mkdir -p "${CORE_ROOT}"/corelib/wasm/"$WASM_OS"
        cp -r artifacts/bin/coreclr/"${WASM_OS}".wasm.Release/IL/* "${CORE_ROOT}"/corelib/wasm/"$WASM_OS"
    done
fi

if [[ "$AOT_BUILD_NEEDED" -eq 1 ]]; then
    # Build NativeAOT sdk for each architecture
    if [ ! -d "${CORE_ROOT}"/aotsdk ]; then
        mkdir -p "${CORE_ROOT}"/aotsdk
    fi
    for ARCH in "${NATIVEAOT_ARCHITECTURES[@]}"; do
        cd "${DIR}"
        ./build.sh -s clr.nativeaotruntime+clr.nativeaotlibs -arch "$ARCH" -c Release --ninja
        mkdir -p "${CORE_ROOT}"/aotsdk/"$ARCH"
        cp -r artifacts/bin/coreclr/"${OS}"."$ARCH".Release/aotsdk/* "${CORE_ROOT}"/aotsdk/"$ARCH"
    done
    if [[ "$WASM_BUILD_NEEDED" -eq 1 ]]; then
        for WASM_OS in "${WASM_OSS[@]}"; do
            cd "${DIR}"
            ./build.sh -s clr.nativeaotruntime+clr.nativeaotlibs -arch wasm -os "$WASM_OS" -c Release --ninja
            mkdir -p "${CORE_ROOT}"/aotsdk/wasm/"$WASM_OS"
            cp -r artifacts/bin/coreclr/"${WASM_OS}".wasm.Release/aotsdk/* "${CORE_ROOT}"/aotsdk/wasm/"$WASM_OS"
        done
    fi
fi

# Runtime build is done, now build the DisassemblyLoader
cd "${DIR}"
./.dotnet/dotnet build -c Release ../../DisassemblyLoader/DisassemblyLoader.csproj -o "${CORE_ROOT}"/DisassemblyLoader

# Install ilspycmd
if [[ "${ILSPYCMD_VERSION}" == "preview" ]]; then
    ./.dotnet/dotnet tool install --tool-path "${CORE_ROOT}"/dotnet-tools ilspycmd --prerelease --add-source https://api.nuget.org/v3/index.json
elif [[ "${ILSPYCMD_VERSION}" == "latest" ]]; then
    ./.dotnet/dotnet tool install --tool-path "${CORE_ROOT}"/dotnet-tools ilspycmd --add-source https://api.nuget.org/v3/index.json
else
    ./.dotnet/dotnet tool install --tool-path "${CORE_ROOT}"/dotnet-tools ilspycmd --version ${ILSPYCMD_VERSION} --add-source https://api.nuget.org/v3/index.json
fi

# Copy the bootstrapping .NET SDK, needed for 'dotnet build'
# Exclude the pdbs as when they are present, when running on Linux we get:
# Error: Image is either too small or contains an invalid byte offset or count.
# System.BadImageFormatException: Image is either too small or contains an invalid byte offset or count.
mv .dotnet/ "${CORE_ROOT}"/
cd "${CORE_ROOT}"/..
XZ_OPT=-2 tar Jcf "${OUTPUT}" --exclude \*.pdb --transform "s,^./,./dotnet-${VERSION}/," -C Core_Root .

echo "ce-build-status:OK"
