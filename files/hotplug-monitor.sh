#!/usr/bin/env bash
# Sends X display to an external monitor, with automatic scale/fb/panning calculation
# Based on user's original script, extended to compute --scale, --fb and --panning.
set -euo pipefail

STATEDIR="/run/monitor-hotplug"
STATEFILE="$STATEDIR/state"
LOCKFILE="$STATEDIR/lock"
INTERNAL="eDP-1" #cambiar si es necesario

WAIT_TRIES=20
WAIT_DELAY=0.1

mkdir -p "$STATEDIR"
exec 9>"$LOCKFILE"
if ! flock -n 9; then
  echo "Another instance is running; exiting."
  exit 0
fi

if [ -n "${WAYLAND_DISPLAY:-}" ]; then
  echo "Wayland detected. This script is for X11. Exiting"
  exit 0
fi

wait_for_outputs() {
  local tries="$WAIT_TRIES"
  local delay="$WAIT_DELAY"

  while (( tries-- > 0 )); do
    local ok=1
    for out in "${CONNECTED[@]}"; do
      xrandr | grep -qE "^$out connected" || ok=0
    done
    (( ok )) && return 0
    sleep "$delay"
  done
  return 1
}

CURRENTSTATE="$(for s in /sys/class/drm/card*-*/status; do
	conn="$(basename "$(dirname "$s")")" #get the connector name
	case "$conn" in
		*eDP*) continue ;; #ignore internal
	esac
	printf "%s=%s\n" "$conn" "$(cat "$s")"
done | sort || true)"

if [ -f "$STATEFILE" ]; then
	OLDSTATE="$(cat "$STATEFILE")"
else
	OLDSTATE=""
fi

printf "%s\n" "$CURRENTSTATE" > "$STATEFILE"

[ "$CURRENTSTATE" = "$OLDSTATE" ] && exit 0

echo "Changes detected, applying..."

CONNECTED=()
XRANDR_CMD=(xrandr --output "$INTERNAL" --off)

while IFS='=' read -r conn status; do
	conn_cardless="${conn#card*-}"

	case "$conn_cardless" in
		HDMI-A-*) conn_cardless="HDMI-${conn_cardless#HDMI-A-}" ;;
    #add other mapping in case drivers use a different fragment
	esac
  if [ "$status" == "connected" ]; then
    CONNECTED+=("$conn_cardless")
  else
    XRANDR_CMD+=(--output "$conn_cardless" --off)
  fi
done <<< "$CURRENTSTATE"

wait_for_outputs || { echo "Timed out waiting for xrandr"; exit 0; }
"${XRANDR_CMD[@]}"
# Helper: get current mode (width height) for an output
get_mode() {
  local out="$1"
  xrandr | awk -v o="$out" '
    new_output {new_output=0
      for(i=1;i<=NF;i++){
        if (match($i, /^[0-9]+x[0-9]+(\+[0-9]+){2}$/)) {
          split($i,a,"+")
          split(a[1],wh,"x")
          print wh[1],wh[2]
          exit
        } else if (match($i, /^[0-9]+x[0-9]+$/)) {
          split($i,wh,"x")
          print wh[1],wh[2]
          exit
        }
      }
    }
    $1==o && $2=="connected" {new_output=1}'
}

# Get internal native resolution
INTERNAL_WH="$(get_mode "$INTERNAL")"
if [ -z "$INTERNAL_WH" ]; then
  echo "Failed to detect internal mode for $INTERNAL; falling back to --auto for internal"
  xrandr --output "$INTERNAL" --auto --primary
  exit 0
fi

INTERNAL_W=$(echo "$INTERNAL_WH" | awk '{print $1}')
INTERNAL_H=$(echo "$INTERNAL_WH" | awk '{print $2}')
echo "Internal resolution: ${INTERNAL_W}x${INTERNAL_H}"

# Turn off detected externals (clean start)
for out in "${CONNECTED[@]}"; do 
  echo "Disabling $out"
  xrandr --output "$out" --off || true
done

# Build arrays for external data
declare -a EXT_W
declare -a EXT_H
declare -a EXT_SCALE
declare -a EXT_SCALED_W
declare -a EXT_SCALED_H
declare -a EXT_POS_X

# Collect information and compute scales
total_left_width=0
max_height="$INTERNAL_H"

for idx in "${!CONNECTED[@]}"; do
  out="${CONNECTED[$idx]}"
  mode="$(get_mode "$out")"
  EXT_POS_X[$idx]=$total_left_width
  if [ -z "$mode" ]; then
    echo "Warning: cannot find current mode for $out, using --auto later"
    EXT_W[$idx]=0
    EXT_H[$idx]=0
    EXT_SCALE[$idx]=1
    EXT_SCALED_W[$idx]=0
    EXT_SCALED_H[$idx]=0
    continue
  fi
  w=$(echo "$mode" | awk '{print $1}')
  h=$(echo "$mode" | awk '{print $2}')
  # compute scale = internal_width / ext_width (so logical widths match)
  scale=$(awk -v iw="$INTERNAL_W" -v ew="$w" 'BEGIN{if(ew==0){print 1; exit} s=iw/ew; if(s<1) s=1; printf("%.8f", s)}')
  # clamp sensible values (avoid ridiculous transforms)
  scale=$(awk -v s="$scale" 'BEGIN{ if(s<1) s=1; if(s>4) s=4; printf("%.8f", s)}')
  # compute scaled pixel sizes and round to integer
  scaled_w=$(awk -v w="$w" -v s="$scale" 'BEGIN{printf("%d", (w*s)+0.5)}')
  scaled_h=$(awk -v h="$h" -v s="$scale" 'BEGIN{printf("%d", (h*s)+0.5)}')
  EXT_W[$idx]=$w
  EXT_H[$idx]=$h
  EXT_SCALE[$idx]=$scale
  EXT_SCALED_W[$idx]=$scaled_w
  EXT_SCALED_H[$idx]=$scaled_h
  total_left_width=$(( total_left_width + scaled_w ))
  if (( scaled_h > max_height )); then max_height=$scaled_h; fi
  echo "Detected $out native ${w}x${h} -> scale ${scale} -> logical ${scaled_w}x${scaled_h}"
done

# Internal position is the sum of all externals' scaled widths (we place externals to the left)
INTERNAL_POS_X=$total_left_width
# Total framebuffer dimensions: internal pos + internal width, and max height
FB_W=$(( INTERNAL_POS_X + INTERNAL_W ))
FB_H=$max_height

# add 1px guard to work around pointer boundary rounding bugs in some drivers
FB_W=$(( FB_W + 1 ))
FB_H=$(( FB_H + 1 ))

# Build xrandr command: set framebuffer, place internal, then externals in order
XRANDR_CMD=(xrandr --fb "${FB_W}x${FB_H}")

# Configure internal explicitly (keep as primary)
XRANDR_CMD+=(--output "$INTERNAL" --mode "${INTERNAL_W}x${INTERNAL_H}" --pos "${INTERNAL_POS_X}x0" --primary)
LAST_ONE="$INTERNAL"
# Configure each external
for idx in "${!CONNECTED[@]}"; do
  out="${CONNECTED[$idx]}"
  w="${EXT_W[$idx]}"
  h="${EXT_H[$idx]}"
  scale="${EXT_SCALE[$idx]}"
  scaled_w="${EXT_SCALED_W[$idx]}"
  scaled_h="${EXT_SCALED_H[$idx]}"
  posx="${EXT_POS_X[$idx]}"

  if [ "$w" -eq 0 ]; then
    # unknown mode -> try auto, place to computed pos but without scale/panning
    XRANDR_CMD+=(--output "$out" --auto --pos "${posx}x0")
  else
    # add the output with scale and panning to reserve the logical area
    XRANDR_CMD+=(--output "$out" --mode "${w}x${h}" --scale "${scale}x${scale}" --pos "${posx}x0" --panning "${scaled_w}x${scaled_h}+${posx}+0")
  fi
  LAST_ONE=$out
done

echo "Running: ${XRANDR_CMD[*]}"

"${XRANDR_CMD[@]}"

if [ "${#CONNECTED[@]}" -gt 0 ]; then #driver bug workaround for HW cursors
    xrandr --output "$INTERNAL" --scale 0.9999x0.9999
fi

# final xrdb / X resources hint: some toolkits require Xft.dpi update to reflow fonts for old apps
# xrdb -merge ~/.Xresources  # uncomment if you manage DPI with Xresources, ignorao

echo "Done."
