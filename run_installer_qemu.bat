@echo off
setlocal
set QEMU="%~dp0tools\qemu\qemu-system-i386.exe"
set FLOPPY="%~dp0build\jlitdos_setup_144m.img"
set TARGET_HDD="%~dp0build\installed_hdd.img"

if not exist %FLOPPY% (
    echo Building JLITDOS 6.22 Setup Floppy and Bootable ISO...
    python "%~dp0build.py"
)

if not exist %TARGET_HDD% (
    echo Creating blank 64 MB target IDE Hard Disk ^(build\installed_hdd.img^)...
    python -c "from pathlib import Path; Path(r'%~dp0build\installed_hdd.img').write_bytes(b'\x00'*(64*1024*1024))"
)

if /I "%~1"=="bootc" (
    echo Booting freshly installed Hard Disk C: ^(build\installed_hdd.img^)...
    %QEMU% -L "%~dp0tools\qemu\share" ^
        -M pc -m 16M ^
        -drive file=%TARGET_HDD%,format=raw,if=ide,index=0 ^
        -boot c ^
        -nic none ^
        -vga std ^
        -audiodev dsound,id=snd0 ^
        -device sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5 ^
        -device adlib,audiodev=snd0
    goto :eof
)

if /I "%~1"=="iso" (
    echo Booting JLITDOS 6.22 Setup from El Torito CD-ROM ISO ^(build\jlitdos_setup.iso^)...
    %QEMU% -L "%~dp0tools\qemu\share" ^
        -M pc -m 16M ^
        -cdrom "%~dp0build\jlitdos_setup.iso" ^
        -drive file=%TARGET_HDD%,format=raw,if=ide,index=0 ^
        -boot d ^
        -nic none ^
        -vga std ^
        -audiodev dsound,id=snd0 ^
        -device sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5 ^
        -device adlib,audiodev=snd0
    goto :eof
)

echo Booting JLITDOS 6.22 Setup Floppy ^(A:^) with Target Hard Disk ^(C:^) in QEMU...
echo   ^(Tip: Run "run_installer_qemu.bat iso" to boot the CD-ROM ISO, or "run_installer_qemu.bat bootc" after installing!^)
%QEMU% -L "%~dp0tools\qemu\share" ^
    -M pc -m 16M ^
    -fda %FLOPPY% ^
    -drive file=%TARGET_HDD%,format=raw,if=ide,index=0 ^
    -boot a ^
    -nic none ^
    -vga std ^
    -audiodev dsound,id=snd0 ^
    -device sb16,audiodev=snd0,iobase=0x220,irq=5,dma=1,dma16=5 ^
    -device adlib,audiodev=snd0
