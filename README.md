# Windows ISO driver updater

To install, run the standalone launcher from the folder where you want the project. It downloads the GitHub archive, creates the WindowsISO-Driver-Updater folder and opens the app. Use the launcher in that folder for later runs.

The download contains separate [tools.7z](WindowsISOupdater/tools.7z) and [drivers.7z](WindowsISOupdater/drivers/drivers.7z) archives. The included portable 7-Zip unpacks the tools during setup. The updater manages the driver archive separately.

The updater adds storage drivers to Windows Setup (WinPE) so technicians can see disks and SSDs during installation. The bundled pack contains 49 packages with 47 distinct INF files. Windows Setup supplies the standard NVMe and SATA AHCI drivers. Use a USB keyboard and mouse when the built-in input devices need model-specific drivers. Install the remaining device drivers after Windows Setup.

## Update an image

1. Put a Windows 10 or 11 x64 ISO directly in `ISO`. If you have an answer file, place it beside the ISO as `ISO\autounattend.xml` before starting. Use standard Windows installation media with `sources\boot.wim` and either `sources\install.wim` or `sources\install.esd`.
2. Double-click [Add-Drivers-to-Windows-ISO.cmd](Add-Drivers-to-Windows-ISO.cmd). The updater opens under your Windows account and automatically selects a single ISO. Use **Select ISO** to pick a different source or choose from several files.
3. Use **Choose drivers** to edit the selection. Click **Start** and approve the Windows administrator prompt if shown. The top bar shows overall progress and the bottom bar tracks the current operation.
4. After completion, click **Open Folder** to open `Output` in File Explorer with the new ISO selected. For Windows 11 26H2, `Windows.iso` produces `Windows_26H2_DriversAdded_iXploiD_.iso`. A repeat build uses `Windows_26H2 (2)_DriversAdded_iXploiD_.iso` to preserve the earlier copy.

The updater detects the release from the build number shared by all editions in `install.wim` or `install.esd`. Windows 11 builds 26100, 26200 and 26300 map to 24H2, 25H2 and 26H2. The updater reuses an existing release tag in the source name and corrects it if it differs from the detected release. For mixed or unknown builds, it keeps the source name without adding a release tag. [Windows 11 release information](https://learn.microsoft.com/en-us/windows/release-health/windows11-release-information) · [Windows 10 release information](https://learn.microsoft.com/en-us/windows/release-health/release-information)

Copy the entire project folder to a local NTFS drive on a Windows 11 x64 PC. The updater uses the included DISM 10.0.26100.9457, its recovery module and Oscdimg 2.56. Windows supplies PowerShell 5.1, Windows Forms, Robocopy, ISO mounting and the WIM mounting drivers. The updater requires administrator access for imaging and recovery.

The updater reads the installation image to set the mounted volume label. File Explorer shows `Windows 11 26H2 Drvd_iXploiD_` or `Windows 10 22H2 Drvd_iXploiD_`, for example. If only the Windows version is known, the label omits the release, as in `Windows 11 Drvd_iXploiD_`. For mixed or unidentified Windows versions, the label is `Windows Drvd_iXploiD_`.

For a 9 GB ISO, allow at least 22 GiB of free workspace. The script checks space before copying the media.

## Driver selection and downloads

The default selection contains two Dell Intel VMD drivers. Dell 20.2.6.1025 covers the common 12th- through 15th-generation controllers in the pack. Dell 21.1.0.1006 covers the two `iaStorVD21.inf` IDs for Core Ultra systems. For a specific machine, choose the OEM version for its controller and firmware mode.

**Choose drivers** controls what goes into `boot.wim`. Search by model, generation or driver type. Selecting another version for the same controller replaces the previous choice, including a choice hidden by the search. **Use defaults** restores the two Dell VMD packages. **Select none** clears the selection. Click **Save** to store your choices for your Windows account.

### Load a driver manually

Each new ISO has a `Drivers` folder with all available storage packages, grouped by vendor, controller and version. At the disk selection screen, select **Load driver**, then **Browse**. Open `Drivers` on the Windows installation volume and choose the folder for the controller. Keep the compatible hardware filter enabled. For an older Dell using Intel VMD device `9A0B`, look for the 11th-generation driver under `Drivers\Dell`. [Dell's Windows Setup instructions](https://www.dell.com/support/kbdoc/en-us/000188116/intel-11th-generation-processors-no-drives-can-be-found-during-windows-10-installation)

Ventoy normally mounts the booted ISO as a virtual CD. Look for the drive containing `sources` and `Drivers`. Its letter can change. With a USB made by extracting the ISO, browse the USB drive itself. [Ventoy ISO mounting](https://www.ventoy.net/en/doc_inject_autorun.html)

`Drivers\Intel Compute Stick\Windows eMMC` contains the x64 `sdbus.inf` and `sdstor.inf` packages from the source WinPE image when present. These are Windows' built-in SD host and MMC drivers. Intel's discontinued Compute Sticks have model-specific firmware and Windows support. The folder is a manual fallback for compatible x64 hardware. [Intel Compute Stick models](https://www.intel.com/content/www/us/en/ark/products/series/84815/intel-compute-sticks.html)

For AMD RAID, select the single three-driver set for the target system. The ASUS AM4 choice covers SATA RAID. The ASUS NVMe_CC package is excluded because its generic `PCI\CC_010802` match overlaps the Windows NVMe controller. Intel RST RAID, VROC, SAS and SmartPQI packages are optional. Some older Intel RST versions can also match Intel NVMe devices, so select those only for the intended hardware.

Place extracted driver folders or archives in `DownloadedDrivers`. The updater checks for Windows x64 storage controllers and their RAID or VMD components. It checks the INF models, catalog signature and referenced files. It skips generic NVMe and AHCI matches, class-wide storage filters, card readers, input devices and platform packages.

Portable 7-Zip reads EXE, ZIP, CAB, 7z, RAR, MSI and other supported archive formats. The updater skips packages it cannot extract and never runs the installers. It reports new driver families in a message and records detections and skips in the activity log and Timing.log. The original downloads remain in place.

Newly detected drivers appear in the ISO's `Drivers` folder. Select them explicitly to include them in `boot.wim`. Signed Intel x64 SD host downloads go into `Drivers\Intel Compute Stick` for manual loading only. Downloaded AMD RAID sets must contain all three components of the same version.

[IncludedDrivers.txt](WindowsISOupdater/drivers/IncludedDrivers.txt) lists the default and optional WinPE packages. Each build log folder contains its own IncludedDrivers.txt with the drivers added to each image index. After servicing, the updater writes this per-index summary to **Drivers Added by iXploiD.txt** in the ISO root.
The updater expands [drivers.7z](WindowsISOupdater/drivers/drivers.7z) once and reuses the unpacked files on later launches. **Compress Drivers** imports any new downloads, updates the archive if needed and removes the unpacked copy. It uses 7-Zip Ultra with the dictionary and thread count chosen for available RAM and CPU capacity. New archives are tested before replacing the previous archive. You can use the driver picker or compress the pack with an empty ISO folder.

## Edition and answer file

The updater services all indexes in `boot.wim` and opens the source ISO read-only. It copies `install.wim` or `install.esd` as supplied, preserving all Windows editions. The storage controller must also have a compatible driver when Windows first boots from the installed disk.

For an ISO directly inside `ISO`, the updater automatically reads `ISO\autounattend.xml` if the source lacks a root answer file. It copies the XML byte-for-byte to the root of the new ISO. A source ISO with its own `autounattend.xml` keeps that file. For a different filename or location, use `-AnswerFile` explicitly with a source that has no embedded answer file.

## Command-line options

Run these commands from the project folder. Replace `New-Windows.iso` with your filename.

```powershell
# Check the copied driver files without mounting an ISO
.\Add-Drivers-to-Windows-ISO.cmd -VerifyDrivers

# Inspect the source, verify its boot catalog and show the edition and driver plan
.\Add-Drivers-to-Windows-ISO.cmd -ReviewOnly -IsoPath '.\ISO\New-Windows.iso'

# Setup-only build in the console
.\Add-Drivers-to-Windows-ISO.cmd -Console -IsoPath '.\ISO\New-Windows.iso'

# Optional external answer file for media without autounattend.xml
.\Add-Drivers-to-Windows-ISO.cmd -IsoPath '.\ISO\New-Windows.iso' -AnswerFile '.\ISO\MyAnswer.xml'
```

Run one ISO at a time. The launcher automatically selects a single ISO directly inside `ISO`. Use a clean source image for each build. The default interface is a single PowerShell Windows Forms window. For a console-only run, put `-Console` first, such as `.\Add-Drivers-to-Windows-ISO.cmd -Console -ReviewOnly`.

## Timing and mount readiness

The live activity log identifies the operation, image index, driver batch, reported INF results and the reason for each wait. The completed window shows the elapsed time and stays open until you click **OK** or close it. **Open logs** opens the current run folder.

Each `WindowsISOupdater\logs` subfolder contains a `Timing.log` with the start time, duration and outcome of each stage. During builds, `Native.log` records the full command before launch, live standard output and errors, and the exit code. `DISM.log` contains the servicing details. The updater reports the current operation every 10 seconds during long waits. File copying and hashing track bytes, and driver installation tracks package counts. The overall bar uses weighted stages, so its percentage measures work completed.

The updater batches approved INF paths in DISM. It processes the AMD RAID components in three passes, first `rcbottom.inf`, then `rcraid.inf`, then `rccfg.inf`. Other drivers share a command up to the Windows command-line size limit. The number of batches depends on the selection and the length of the driver paths. [DISM driver servicing](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/dism-driver-servicing-command-line-options-s14?view=windows-11)

When DISM rejects a driver, the updater logs the INF, image index and reason, then continues with the remaining packages. It retries unresolved packages in smaller batches if necessary. The activity panel and `SkippedDrivers.csv` in the run log show the skips. A failure to mount, commit or build the image stops the run. If no drivers were added, the updater stops before creating the ISO.

The updater uses DISM's `/Optimize` mount option. It checks readiness immediately and proceeds as soon as Windows reports a readable volume, a mounted driver store or a released directory. If a resource is still unavailable, it retries after 100 milliseconds and increases the interval up to one second. The default 180-second limit applies to readiness checks only. DISM itself runs to completion. To extend the readiness limit, add `-MountTimeoutSeconds 300`.

## Automatic recovery

Before reporting completion, the updater removes its temporary build and driver-pack directories. It deletes `WindowsISOupdater\work` when empty and preserves any other files in it. The next operation creates the folder as needed.

On launch the updater checks for interrupted builds and private staging directories. It releases recorded ISO mounts and discards its interrupted WIM mounts, including mounts that need remounting before release. Once Windows releases a mount, the updater clears the associated temporary directory. It preserves unrelated mounts, source ISOs and completed output.

If another servicing process is still using the files, let it finish and relaunch the updater. In console mode, use **Ctrl+C** for normal cancellation. The command `.\Add-Drivers-to-Windows-ISO.cmd -Console -CompressDrivers` runs the archive action and automatic recovery. The original `-Cleanup` switch is also available.

## Stored files

| Location | Contents |
| --- | --- |
| [drivers](WindowsISOupdater/drivers/) | Single 7z archive and temporary unpacked cache |
| [tools](WindowsISOupdater/tools/) | PowerShell scripts, driver model names, portable 7-Zip, x64 DISM and Oscdimg |
| `WindowsISOupdater\logs` | Run logs and interrupted build records |
| `WindowsISOupdater\settings` | Driver exclusions per Windows account |
| `WindowsISOupdater\work` | Temporary staging directories created as needed |

The updater loads the bundled driver plan and any imported packages and filters it by the target build. DISM uses `/CheckIntegrity` for WIM mounts and commits. Oscdimg uses UDF 1.02, the boot order file and both BIOS and UEFI entries. It skips duplicate-file hashing for faster ISO creation. The normal build skips whole-ISO hashing, file-by-file comparisons, installed driver inventory scans and remounting the finished ISO. The updater records the output path and elapsed time in `Build-Result.json` after cleanup.

Use `-ReviewOnly` to calculate the source ISO SHA-256 and review the boot catalog. Use `-VerifyDrivers` to check the bundled and imported driver files.

The repository was validated on Windows 11 x64 boot build 26100 and Pro build 26300. The updater checks image architecture, edition, the bundled DISM version and required dependencies for each new source. Windows 10 x64 media uses the same checks. ARM64, split SWM media and ISOs without the standard BIOS/UEFI boot images are outside this workflow. Test new media on the intended hardware before relying on its storage support.

