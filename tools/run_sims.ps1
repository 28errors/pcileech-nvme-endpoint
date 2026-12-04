# run_sims.ps1 - build and run every self-checking testbench.
#
# Each bench gets its own working directory under build/sim_<name> so the
# generated snapshot and logs do not collide. Memory files the bench loads are
# copied in, because $readmemh resolves relative to the working directory.
#
# Usage:  powershell -ExecutionPolicy Bypass -File tools\run_sims.ps1
#
# Vivado: set XILINX_VIVADO to the install root, or install 2024.2 in the
# default location. 2022.1 is kept as a last-resort fallback.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$x = if ($env:XILINX_VIVADO) {
       Join-Path $env:XILINX_VIVADO 'bin'
     } elseif (Test-Path 'C:\Xilinx\Vivado\2024.2\bin') {
       'C:\Xilinx\Vivado\2024.2\bin'
     } else {
       'C:\Xilinx\Vivado\2022.1\bin'
     }

$benches = @(
  @{ name = 'framer'; top = 'tb_tlp_rx_framer';
     files = @('rtl\tlp_rx_framer.sv', 'sim\tb_tlp_rx_framer.sv'); mem = @() },
  @{ name = 'cfg';    top = 'tb_nvme_cfg_responder';
     files = @('rtl\nvme_cfg_responder.sv', 'sim\tb_nvme_cfg_responder.sv'); mem = @('config_shadow.mem') },
  @{ name = 'bar0';   top = 'tb_nvme_bar0';
     files = @('rtl\donor_fp_pkg.sv', 'rtl\nvme_regs.sv', 'rtl\nvme_bar0.sv', 'sim\tb_nvme_bar0.sv'); mem = @() },
  @{ name = 'hm';     top = 'tb_nvme_host_mem';
     files = @('rtl\nvme_host_mem.sv', 'sim\tb_nvme_host_mem.sv'); mem = @() },
  @{ name = 'admin';  top = 'tb_nvme_admin';
     files = @('rtl\nvme_admin.sv', 'sim\tb_nvme_admin.sv');
     mem = @('id_ctrl.mem', 'id_ns.mem', 'log_01.mem', 'log_02.mem', 'log_03.mem', 'log_05.mem', 'log_06.mem') },
  @{ name = 'io';     top = 'tb_nvme_io';
     files = @('rtl\nvme_io.sv', 'rtl\nvme_lba_ram.sv', 'sim\tb_nvme_io.sv'); mem = @() }
)

$fails = 0

foreach ($b in $benches) {
  $work = Join-Path $root "build\sim_$($b.name)"
  New-Item -ItemType Directory -Force -Path $work | Out-Null

  foreach ($m in $b.mem) {
    Copy-Item (Join-Path $root "rtl\rom\$m") $work -Force
  }

  $srcs = $b.files | ForEach-Object { Join-Path $root $_ }

  Push-Location $work
  try {
    & "$x\xvlog.bat" -sv @srcs 2>&1 | Select-String -Pattern 'ERROR' | ForEach-Object { $_.Line }
    & "$x\xelab.bat" -debug typical $b.top -s "$($b.name)_snap" 2>&1 |
      Select-String -Pattern 'ERROR' | ForEach-Object { $_.Line }
    $out = & "$x\xsim.bat" "$($b.name)_snap" -R 2>&1
  } finally {
    Pop-Location
  }

  $line = $out | Select-String -Pattern 'PASS:|FAILED' | Select-Object -First 1
  if ($line -and ($line.Line -match 'PASS:')) {
    Write-Host ("  PASS  {0,-8} {1}" -f $b.name, $line.Line.Trim())
  } else {
    Write-Host ("  FAIL  {0,-8} {1}" -f $b.name, ($(if ($line) { $line.Line.Trim() } else { 'no result' })))
    $fails++
  }
}

if ($fails -eq 0) { Write-Host "`nALL BENCHES PASSED" }
else              { Write-Host "`n$fails BENCH(S) FAILED"; exit 1 }
