# Code taken from: https://github.com/mumax/3/blob/master/deploy/deploy_windows.ps1
# This script compiles mumax3 for windows 10 against multiple cuda versions.

param ( # Optional arguments. Example usage: ./deploy_windows.ps1 -CUDA_VERSIONS 12.6 -CUDA_CC 86
    [String[]]$CUDA_VERSIONS = ("10.0","10.1","10.2","11.0","12.0","12.6","12.9"), # The cuda versions against which we will compile mumax3
    [Int[]]$CUDA_CC, # The compute capabilities for which PTX will be compiled. Default: all CC supported by the CUDA version.
    [String[]]$CUDA_KERNELS, # List of which CUDA kernels in ../cuda should be (re)compiled. Default: all of them.
    [switch]$REUSE_WRAPPERS # Whether to use files like "zhangli2_wrapper.go_win_cuda12.9.tmp" as wrappers without recompiling. Linux wrappers are prioritized if present.
)

function Find-MSVCBin {
    param([string]$VersionRange) # e.g. "[17.0,18.0)" for VS2022, "[15.0,16.0)" for VS2017

    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) { return $null }

    $installPath = & $vswhere -version $VersionRange -latest -property installationPath `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 2>$null

    if (-not $installPath) { return $null }

    # Pick the newest MSVC toolset folder inside the installation
    $msvcDir = Join-Path $installPath "VC\Tools\MSVC"
    if (-not (Test-Path $msvcDir)) { return $null }

    $latestToolset = Get-ChildItem $msvcDir -Directory | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $latestToolset) { return $null }

    $binPath = Join-Path $latestToolset.FullName "bin\Hostx64\x64"
    if (Test-Path (Join-Path $binPath "cl.exe")) { return $binPath }
    return $null
}

foreach ($CUDA_VERSION_STR in $CUDA_VERSIONS ) {
    # The final location of executables and libraries ready to be shipped to the user.
    $builddir = "build/mumax3.12_windows_cuda$CUDA_VERSION_STR"

    # The nvidia toolkit installer for CUDA 12.6 should have set the environment 
    # variable CUDA_PATH_V12_6 which points to the root directory of the 
    # CUDA toolbox (or similar for other CUDA versions).
    $CUDA_VERSION = [Version]::Parse($CUDA_VERSION_STR) # Convert to Version type for easy handling and comparison
    $CUDA_ENV_VAR_NAME = "CUDA_PATH_V$($CUDA_VERSION.Major)_$($CUDA_VERSION.Minor)"
    $CUDA_HOME = [Environment]::GetEnvironmentVariable($CUDA_ENV_VAR_NAME, "Machine") # "Machine" for system-wide environment variables
    if ( -not $CUDA_HOME -or (-not ( Test-Path $CUDA_HOME )) ) {
        Write-Output "CUDA version $CUDA_VERSION_STR does not seem to be installed"
        Write-Output "(system-wide environment variable $CUDA_ENV_VAR_NAME does not exist or points to nonexistent directory)"
        exit
    }

    #! SUBSTITUTE YOUR OWN PATH TO cl.exe BELOW
    # Not every CUDA version is compatible with any Visual C/C++ version: compiling for CUDA <11.6 requires VS <=2017.
    # See VS/CUDA compatibility matrix at https://quasar.ugent.be/files/doc/cuda-msvc-compatibility.html (with old VS downloads available).
    $VS2022 = Find-MSVCBin "[17.0,18.0)"
    if (-not $VS2022) { $VS2022 = "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Tools\MSVC\14.44.35207\bin\Hostx64\x64" }

    $VS2017 = Find-MSVCBin "[15.0,16.0)"
    if (-not $VS2017) { $VS2017 = "C:\Program Files (x86)\Microsoft Visual Studio\2017\Community\VC\Tools\MSVC\14.16.27023\bin\Hostx64\x64" }

    switch ($CUDA_VERSION) {
        { $_ -lt [Version]::new(11.6) } { $CCBIN = $VS2017 }
        { $_ -ge [Version]::new(11.6) } { $CCBIN = if ($VS2022) { $VS2022 } else { $VS2017 } }
        default { Write-Output "Failed to parse CUDA version $CUDA_VERSION_STR"; exit 1 }
    }

    if (-not $CCBIN -or -not (Test-Path $CCBIN)) {
        Write-Output "Compatible Visual Studio C++ build tools (cl.exe) not found for CUDA $CUDA_VERSION_STR"
        exit 1
    } else {
        Write-Output "Using CCBIN=$CCBIN"
    }

    # We will compile the kernels for all supported architectures
    # See supported CC for each CUDA version at https://stackoverflow.com/a/28933055
    # See min. driver version for each CUDA version at https://docs.nvidia.com/deploy/cuda-compatibility/#minor-version-compatibility
    if ($CUDA_CC) {
        $cc_list = $CUDA_CC
    } else {
        switch ($CUDA_VERSION_STR) {
            "10.0" { $cc_list = 50,52,53,60,61,62,70,72,75 } # Min. Windows driver: >=411.31
            "10.1" { $cc_list = 50,52,53,60,61,62,70,72,75 } # Min. Windows driver: >=418.96
            "10.2" { $cc_list = 50,52,53,60,61,62,70,72,75 } # Min. Windows driver: >=441.22
            "11.0" { $cc_list = 50,52,53,60,61,62,70,72,75,80 } # Min. Windows driver: >=452.39
            "12.0" { $cc_list = 50,52,53,60,61,62,70,72,75,80,86,87,89,90 } # Min. Windows driver: >=527.41
            "12.6" { $cc_list = 50,52,53,60,61,62,70,72,75,80,86,87,89,90 } # Highest CUDA supporting CC < 7.5
            "12.9" { $cc_list =                         75,80,86,87,89,90,100,120 }
            default { Write-Output "Unsupported CUDA version: $CUDA_VERSION_STR"; exit 1 }
        }
    }

    # The NVIDIA compiler which will be used to compile the cuda kernels
    $NVCC = "${CUDA_HOME}/bin/nvcc.exe"
    
    # overwrite the CGO flags to make sure that mumax3 is compiled against the
    # specified cuda version.
    $env:CGO_LDFLAGS="-lcufft -lcurand -lcuda -L `"$CUDA_HOME/lib/x64`""
    $env:CGO_CFLAGS="-I `"$CUDA_HOME/include`" -w"

    # Enter the cuda directory to (re)compile the cuda kernels
    Set-Location ../cuda
        go build .\cuda2go.go

        if ($CUDA_KERNELS.Length -eq 0) {
            $cudafiles = Get-ChildItem -filter "*.cu"
        } else {
            $cudafiles = Get-ChildItem -Filter "*.cu" | Where-Object {$CUDA_KERNELS -contains $_.BaseName}
        }

        foreach ($cudafile in $cudafiles) {
            $kernelname = $cudafile.basename
            Remove-Item "${kernelname}_*.ptx"
            Remove-Item "${kernelname}_*wrapper.go"

            $tmpname_win = "${kernelname}_wrapper.go_win_cuda${CUDA_VERSION_STR}.tmp"
            $tmpname_linux = $tmpname_win -replace '_win_', '_linux_'
            $wrappername = "${kernelname}_wrapper.go"
            $wrappercopied = $false

            if ($REUSE_WRAPPERS) { # Building wrappers on Windows for all CC/CUDA takes hours, but only minutes on Linux
                if (Test-Path $tmpname_linux) { # Linux wrappers can only exist if they were manually put there, so these have highest priority
                    Copy-Item $tmpname_linux $wrappername -Force
                    $wrapperCopied = $true
                    Write-Output "Reusing ${tmpname_linux} for ${wrappername}"
                } elseif (Test-Path $tmpname_win) {
                    Copy-Item $tmpname_win $wrappername -Force
                    $wrapperCopied = $true
                    Write-Output "Reusing ${tmpname_win} for ${wrappername}"
                }
            }
            if (-not $wrappercopied) {
                foreach ($cc in $cc_list) {
                    & $NVCC -ccbin "`"${CCBIN}`"" -Xptxas -O3 -ptx `
                        -gencode="arch=compute_${cc},code=sm_${cc}" `
                        "${cudafile}" -o "${kernelname}_${cc}.ptx"
                }
                & .\cuda2go $cudafile
                gofmt -w $wrappername
                Copy-Item $wrappername -Destination $tmpname_win
            }
        }
    Set-Location ../deploy

    # Compile all mumax3 packages and executables. Determine the commit hash and pass it along.
    $COMMIT_HASH = git rev-parse --short HEAD 2>$null
    if (-not $COMMIT_HASH) {
        $COMMIT_HASH = "unknown"
        Write-Host "Warning: Could not determine Git commit hash. Using 'unknown'."
    }
    go install -ldflags "-X main.commitHash=$COMMIT_HASH" -v "github.com/mumax/3/..."

    # Copy the mumax3 executables and the used cuda libraries to the build directory
    Remove-Item -ErrorAction Ignore -Recurse ${builddir}
    Remove-Item -ErrorAction Ignore "${builddir}.zip"
    New-Item -ItemType "directory" ${builddir} 
    Copy-Item ${env:GOPATH}/bin/mumax3.exe -Destination ${builddir}
    Copy-Item ${env:GOPATH}/bin/mumax3-convert.exe -Destination ${builddir}
    Copy-Item ${env:GOPATH}/bin/mumax3-server.exe -Destination ${builddir}
    Copy-Item ../LICENSE -Destination ${builddir}
    Copy-Item ${CUDA_HOME}/bin/cufft64*.dll -Destination ${builddir}
    Copy-Item ${CUDA_HOME}/bin/curand64*.dll -Destination ${builddir}

    # Finally, put everything in a single archive
    Compress-Archive -Path ${builddir}/* -DestinationPath "${builddir}.zip"
}