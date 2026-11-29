#!/bin/bash

shopt -s nullglob

# Overridable so the CPU-temperature and platform-sensor discovery can be
# exercised against fixture hwmon trees, mirroring the DRM root below.
hwmon_root="${OMARCHY_SYSMON_HWMON_ROOT:-/sys/class/hwmon}"

for hwmon in "$hwmon_root"/hwmon*; do
  [[ -r "$hwmon/name" ]] || continue
  IFS= read -r name <"$hwmon/name"
  [[ "$name" == "coretemp" || "$name" == "k10temp" || "$name" == "zenpower" ]] || continue

  selected=""
  for label_file in "$hwmon"/temp*_label; do
    IFS= read -r label <"$label_file"
    if [[ "$label" == "Package id 0" || "$label" == "Tctl" ]]; then
      candidate="${label_file%_label}_input"
      [[ -r "$candidate" ]] && selected="$candidate"
      break
    fi
  done

  if [[ -z "$selected" ]]; then
    for candidate in "$hwmon"/temp*_input; do
      [[ -r "$candidate" ]] && selected="$candidate" && break
    done
  fi

  if [[ -n "$selected" ]]; then
    printf 'cpu_temp\t%s\n' "$selected"
    break
  fi
done

# Apple Silicon (Asahi Linux) publishes no package sensor at all — the SoC's
# die temperatures live in the PMU and never reach sysfs — so x86-only driver
# matching above finds nothing. The SMC hwmon driver instead carries labelled
# platform sensors: peripheral temperatures and power rails, including a
# heatpipe power estimate that tracks the heat the SoC is dissipating. Those
# are listed here so the panel can show every reading that does exist.
for hwmon in "$hwmon_root"/hwmon*; do
  [[ -r "$hwmon/name" ]] || continue
  IFS= read -r name <"$hwmon/name"
  [[ "$name" == "macsmc_hwmon" ]] || continue

  for input in "$hwmon"/temp*_input; do
    [[ -r "$input" ]] || continue
    label=""
    label_file="${input%_input}_label"
    if [[ -r "$label_file" ]]; then
      IFS= read -r label <"$label_file"
      # sysfs labels may carry trailing padding; trim whitespace from both
      # ends without touching spaces inside the label itself.
      label="${label#"${label%%[![:space:]]*}"}"
      label="${label%"${label##*[![:space:]]}"}"
    fi
    if [[ -z "$label" ]]; then
      # ".../temp3_input" -> "Temperature 3"
      label="Temperature ${input##*temp}"
      label="${label%_input}"
    fi
    printf 'platform_sensor\t%s\ttemp\t%s\n' "$input" "$label"
  done

  for input in "$hwmon"/power*_input; do
    [[ -r "$input" ]] || continue
    label=""
    label_file="${input%_input}_label"
    if [[ -r "$label_file" ]]; then
      IFS= read -r label <"$label_file"
      label="${label#"${label%%[![:space:]]*}"}"
      label="${label%"${label##*[![:space:]]}"}"
    fi
    if [[ -z "$label" ]]; then
      # ".../power2_input" -> "Power 2"
      label="Power ${input##*power}"
      label="${label%_input}"
    fi
    printf 'platform_sensor\t%s\tpower\t%s\n' "$input" "$label"
  done

  # Fans: the input path plus the driver's RPM window, so the panel can poll
  # live speeds straight from sysfs without shelling out.
  for input in "$hwmon"/fan*_input; do
    [[ -r "$input" ]] || continue
    label=""
    label_file="${input%_input}_label"
    if [[ -r "$label_file" ]]; then
      IFS= read -r label <"$label_file"
      label="${label#"${label%%[![:space:]]*}"}"
      label="${label%"${label##*[![:space:]]}"}"
    fi
    fan_index="${input##*fan}"
    fan_index="${fan_index%_input}"
    [[ -z "$label" ]] && label="Fan $fan_index"
    min=""
    [[ -r "${input%_input}_min" ]] && IFS= read -r min <"${input%_input}_min"
    max=""
    [[ -r "${input%_input}_max" ]] && IFS= read -r max <"${input%_input}_max"
    printf 'fan\t%s\t%s\t%s\t%s\t%s\n' "$input" "$fan_index" "$label" "${min:-0}" "${max:-0}"
  done

  break
done

for block_path in /sys/class/block/*; do
  device="${block_path##*/}"
  [[ -e "$block_path/partition" ]] && continue
  [[ -e "$block_path/device" ]] || continue
  case "$device" in
    loop*|ram*|zram*|fd*|sr*) continue ;;
  esac
  printf 'disk\t%s\n' "$device"
done

# GPU. Vendors expose different subsets, so each sensor is probed on its own
# rather than gated behind one capability:
#
#   amdgpu        gpu_busy_percent, hwmon temperature (temp1_input), mem_info_vram_*
#   i915          hwmon temperature only (temp1_input); no device-wide busy
#                 counter exists in sysfs, utilisation needs the PMU or
#                 per-client fdinfo
#   xe            hwmon temperature only, but as temp2_input: xe's hwmon ABI
#                 numbers package temp starting at 2, there is no temp1 (see
#                 Documentation/ABI/testing/sysfs-driver-intel-xe-hwmon)
#   nouveau       hwmon temperature only (temp1_input)
#   NVIDIA prop.  nothing readable via sysfs at all, not even temperature —
#                 every reading goes through NVML. When nvidia-smi is
#                 installed the card is reported as a `gpu_nvidia` record
#                 (binary, PCI slot, runtime-PM status file) and the panel
#                 queries it once per sample, skipping the query while the
#                 card is runtime-suspended so polling never wakes it.
#
# Cards are ranked so an NVIDIA card readable through nvidia-smi wins (it is
# the discrete adapter on every hybrid laptop), then one publishing
# utilisation, then by video memory. That keeps the discrete adapter on hybrid
# systems without hardcoding device IDs, and still reports a temperature-only
# card when it is all there is.
# Overridable so the discovery logic can be exercised against fixture trees
# that stand in for hardware this machine does not have.
drm_root="${OMARCHY_SYSMON_DRM_ROOT:-/sys/class/drm}"

# Set but empty disables NVIDIA support; unset falls back to PATH.
if [[ -v OMARCHY_SYSMON_NVIDIA_SMI ]]; then
  nvidia_smi="$OMARCHY_SYSMON_NVIDIA_SMI"
else
  nvidia_smi="$(command -v nvidia-smi 2>/dev/null || true)"
fi
[[ -n "$nvidia_smi" && -x "$nvidia_smi" ]] || nvidia_smi=""

best_rank=-1
best_vram=-1
gpu_busy=""
gpu_temp=""
gpu_vram_used=""
gpu_vram_total=""
gpu_nvidia=""

for card in "$drm_root"/card*; do
  name="${card##*/}"
  [[ "$name" =~ ^card[0-9]+$ ]] || continue
  device="$card/device"
  [[ -d "$device" ]] || continue

  driver=""
  slot=""
  if [[ -r "$device/uevent" ]]; then
    while IFS='=' read -r key value; do
      case "$key" in
        DRIVER) driver="$value" ;;
        PCI_SLOT_NAME) slot="$value" ;;
      esac
    done <"$device/uevent"
  fi

  if [[ "$driver" == "nvidia" && -n "$nvidia_smi" && -n "$slot" ]]; then
    if (( best_rank < 3 )); then
      best_rank=3
      best_vram=0
      gpu_busy=""
      gpu_temp=""
      gpu_vram_used=""
      gpu_vram_total=""
      runtime_status=""
      [[ -r "$device/power/runtime_status" ]] && runtime_status="$device/power/runtime_status"
      gpu_nvidia="$nvidia_smi"$'\t'"$slot"$'\t'"$runtime_status"
    fi
    continue
  fi

  busy=""
  [[ -r "$device/gpu_busy_percent" ]] && busy="$device/gpu_busy_percent"

  # temp1_input covers amdgpu, i915, and nouveau. xe has no temp1 at all —
  # its package sensor starts numbering at temp2 — so that is checked as a
  # fallback rather than a replacement.
  temp=""
  for hwmon in "$device"/hwmon/hwmon*; do
    if [[ -r "$hwmon/temp1_input" ]]; then
      temp="$hwmon/temp1_input"
    elif [[ -r "$hwmon/temp2_input" ]]; then
      temp="$hwmon/temp2_input"
    else
      continue
    fi
    break
  done

  # Nothing readable here — an NVIDIA card on the proprietary driver without
  # nvidia-smi installed, or a display-only device. Reporting it would mean a panel full of dashes.
  [[ -n "$busy" || -n "$temp" ]] || continue

  vram=0
  [[ -r "$device/mem_info_vram_total" ]] && IFS= read -r vram <"$device/mem_info_vram_total"
  [[ "$vram" =~ ^[0-9]+$ ]] || vram=0

  if [[ -n "$busy" ]]; then rank=2; else rank=1; fi
  if (( rank > best_rank )) || { (( rank == best_rank )) && (( vram > best_vram )); }; then
    best_rank=$rank
    best_vram=$vram
    gpu_busy="$busy"
    gpu_temp="$temp"
    gpu_nvidia=""
    gpu_vram_used=""
    gpu_vram_total=""
    [[ -r "$device/mem_info_vram_used" ]] && gpu_vram_used="$device/mem_info_vram_used"
    [[ -r "$device/mem_info_vram_total" ]] && gpu_vram_total="$device/mem_info_vram_total"
  fi
done

[[ -n "$gpu_busy" ]] && printf 'gpu_busy\t%s\n' "$gpu_busy"
[[ -n "$gpu_temp" ]] && printf 'gpu_temp\t%s\n' "$gpu_temp"
[[ -n "$gpu_vram_used" ]] && printf 'gpu_vram_used\t%s\n' "$gpu_vram_used"
[[ -n "$gpu_vram_total" ]] && printf 'gpu_vram_total\t%s\n' "$gpu_vram_total"
[[ -n "$gpu_nvidia" ]] && printf 'gpu_nvidia\t%s\n' "$gpu_nvidia"
exit 0
