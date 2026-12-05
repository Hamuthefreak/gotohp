#!/usr/bin/env bash
# gotohp-sync - push a Watermelon Backup node directory to Google Photos.
#
# gotohp has no server or watch mode: it uploads files that already sit on
# disk. This script is the missing "receive" half of the pipeline, meant to run
# unattended from gotohp-sync.timer.
#
# Reliability properties this script is responsible for:
#   * one run at a time (flock); a run that overlaps another exits quietly
#   * a file is uploaded only after its size and mtime survived a full scan
#     interval, so an SFTP upload still in flight is never handed to gotohp
#   * a ledger keeps finished files from being re-hashed on every run
#   * a failing file is isolated from the rest of its batch, so one bad file
#     cannot hold back a whole month
#   * nothing is ever parked or skipped silently: a file that cannot upload
#     stays pending, is retried, and keeps the unit red until it is dealt with
#   * no single gotohp call can hang the whole night: it is stopped after
#     UPLOAD_TIMEOUT, and a batch that fails outright is retried after a pause
#   * a node too full to accept the next file says so once, instead of failing
#     every upload for its own reason
#
# Exit status: 0 = nothing to do, or all pending files uploaded.
#              1 = at least one file is still pending (files are kept).
#              2 = configuration or state problem.

set -Eeuo pipefail

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
warn() { log "WARN: $*" >&2; }
die() {
	log "ERROR: $*" >&2
	[[ -n ${ACTIVITY:-} ]] && write_activity error 0 0 "" "$*" 2
	exit 2
}

CONFIG_FILE=${GOTOHP_SYNC_CONFIG:-/etc/gotohp-sync/config.env}
# shellcheck disable=SC1090
if [[ -r $CONFIG_FILE ]]; then
	. "$CONFIG_FILE"
fi

SRC_DIR=${SRC_DIR:-/srv/watermelon/repo}
STATE_DIR=${STATE_DIR:-/var/lib/gotohp-sync}
GOTOHP_BIN=${GOTOHP_BIN:-/usr/local/bin/gotohp-cli}
GOTOHP_CONFIG=${GOTOHP_CONFIG:-$STATE_DIR/gotohp.config}
ACCOUNT=${ACCOUNT:-}
# folder=email pairs, comma separated: a top-level folder of the node can be
# uploaded to its own Google account. Empty means every file uses ACCOUNT.
ACCOUNT_MAP=${ACCOUNT_MAP:-}
# UTC HH:MM-HH:MM during which uploads may run. Empty means always.
RUN_WINDOW=${RUN_WINDOW:-}
THREADS=${THREADS:-3}
BATCH_SIZE=${BATCH_SIZE:-200}
DELETE_AFTER_UPLOAD=${DELETE_AFTER_UPLOAD:-false}
PAIR_LIVE_PHOTOS=${PAIR_LIVE_PHOTOS:-true}
DRY_RUN=${DRY_RUN:-false}
NORMALIZE_DATES=${NORMALIZE_DATES:-true}

# Mirrors the upload flags of gotohp-cli. The dashboard writes these; every one
# is optional and defaults to the behaviour the relay shipped with.
SAVER=${SAVER:-false}
USE_QUOTA=${USE_QUOTA:-false}
FORCE_UPLOAD=${FORCE_UPLOAD:-false}
DISABLE_FILTER=${DISABLE_FILTER:-false}
DATE_FROM_FILENAME=${DATE_FROM_FILENAME:-false}
EXCLUDE_PATTERN=${EXCLUDE_PATTERN:-}
ALBUM=${ALBUM:-}
UPLOAD_INCOMPLETE_LIVE=${UPLOAD_INCOMPLETE_LIVE:-false}
UPDATE_EXISTING_TO_LIVE=${UPDATE_EXISTING_TO_LIVE:-false}
IGNORE_APPLE_METADATA=${IGNORE_APPLE_METADATA:-false}
LOG_LEVEL=${LOG_LEVEL:-warn}

# No single gotohp invocation may run forever. A connection can stall without
# ever closing, and a hung CLI inside a oneshot unit would stop the timer from
# ever firing again - one dead upload would silence the relay for the night. A
# generous per-call limit turns that into a failed batch, which is retried.
# 0 disables the limit (not recommended).
UPLOAD_TIMEOUT=${UPLOAD_TIMEOUT:-1800}

# A whole batch failing is often a blip - the link drops, Google answers 429, the
# router restarts. An unattended run waits and tries the batch again before it
# decides the account or the network is gone and ends early.
NETWORK_RETRIES=${NETWORK_RETRIES:-2}
NETWORK_RETRY_DELAY=${NETWORK_RETRY_DELAY:-30}

# Below this much free space on the node nothing new can arrive, so a run that
# cannot free any is stopped with a reason instead of reporting hundreds of
# unrelated upload failures. Deletion makes this a warning: uploading is what
# frees the space then.
MIN_FREE_MB=${MIN_FREE_MB:-500}

[[ -d $SRC_DIR ]] || die "SRC_DIR '$SRC_DIR' is not a directory"
[[ -x $GOTOHP_BIN ]] || die "GOTOHP_BIN '$GOTOHP_BIN' is not executable"
[[ -r $GOTOHP_CONFIG ]] || die "GOTOHP_CONFIG '$GOTOHP_CONFIG' is missing - add a Google account first"
command -v flock >/dev/null 2>&1 || die "flock not found (install util-linux)"

case $LOG_LEVEL in debug | info | warn | error) ;; *) die "LOG_LEVEL must be debug, info, warn or error" ;; esac
if [[ $PAIR_LIVE_PHOTOS != true ]] &&
	[[ $UPLOAD_INCOMPLETE_LIVE == true || $UPDATE_EXISTING_TO_LIVE == true || $IGNORE_APPLE_METADATA == true ]]; then
	warn "Live Photo matching options are ignored because PAIR_LIVE_PHOTOS is false"
fi

install -d -m 0700 "$STATE_DIR"

# --- when may a run upload ------------------------------------------------
# A nightly window keeps the box quiet when nobody asked it to work, and keeps
# several phones from sharing the line in the evening. Times are UTC, like every
# other timestamp this file prints. Empty RUN_WINDOW means "any time".
window_minutes() {
	local hh mm
	[[ $1 =~ ^([0-9]{2}):([0-9]{2})$ ]] || return 1
	hh=$((10#${BASH_REMATCH[1]}))
	mm=$((10#${BASH_REMATCH[2]}))
	((hh < 24 && mm < 60)) || return 1
	printf '%s' $((hh * 60 + mm))
}

outside_window() {
	local start end now
	[[ -n $RUN_WINDOW ]] || return 1
	start=$(window_minutes "${RUN_WINDOW%%-*}") || die "RUN_WINDOW must be HH:MM-HH:MM, got '$RUN_WINDOW'"
	end=$(window_minutes "${RUN_WINDOW##*-}") || die "RUN_WINDOW must be HH:MM-HH:MM, got '$RUN_WINDOW'"
	now=$((10#$(date -u +%H) * 60 + 10#$(date -u +%M)))
	if ((start <= end)); then
		((now < start || now >= end))
	else
		# A window that runs past midnight, e.g. 22:00-06:00.
		((now < start && now >= end))
	fi
}

exec 9>"$STATE_DIR/sync.lock"
if ! flock -n 9; then
	log "another run is still in progress, leaving this one to it"
	exit 0
fi

LEDGER=$STATE_DIR/uploaded.tsv
CURRENT=$STATE_DIR/scan.current
PREVIOUS=$STATE_DIR/scan.previous
ELIGIBLE=$STATE_DIR/eligible.tmp
LAST_RESULT=$STATE_DIR/last-run.json
GOTOHP_LOG=$STATE_DIR/gotohp.log
FAILURES_LOG=$STATE_DIR/failures.log
ACTIVITY=$STATE_DIR/activity.json
RUN_ID=$(date -u +%Y%m%dT%H%M%SZ).$$
RUN_STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)

touch "$LEDGER"

# The CLI log is append-only and a long backfill can make it large; keep the
# tail the dashboard actually shows and nothing more.
if [[ -f $GOTOHP_LOG ]] && (($(wc -c <"$GOTOHP_LOG") > 1048576)); then
	tail -c 262144 "$GOTOHP_LOG" >"$GOTOHP_LOG.trim" && mv -f "$GOTOHP_LOG.trim" "$GOTOHP_LOG"
fi

# --- live activity ---------------------------------------------------------
# One small JSON file describes what this run is doing right now. The control
# agent ships it to the dashboard, which is how a browser sees "uploading 12 of
# 300" instead of only the result of the last finished run. Best effort: it
# must never be the reason an upload stops.
json_text() {
	printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\010\013\014\016-\037'
}

write_activity() {
	local phase=$1 up=${2:-0} pend=${3:-0} current=${4:-} message=${5:-} code=${6:-null}
	local batch=${7:-0} batches=${8:-0} tmp
	tmp=$(mktemp "$STATE_DIR/activity.XXXXXX" 2>/dev/null) || return 0
	printf '{"run_id":"%s","phase":"%s","started_at":"%s","updated_at":"%s","total":%d,"uploaded":%d,"pending":%d,"batches":%d,"batch":%d,"current":"%s","message":"%s","exit":%s}\n' \
		"$RUN_ID" "$phase" "$RUN_STARTED" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		"${settled:-0}" "$up" "$pend" "$batches" "$batch" \
		"$(json_text "$current")" "$(json_text "$message")" "$code" >"$tmp" 2>/dev/null || {
		rm -f "$tmp"
		return 0
	}
	chmod 0640 "$tmp" 2>/dev/null || true
	mv -f "$tmp" "$ACTIVITY" 2>/dev/null || rm -f "$tmp"
	return 0
}

# Extensions Google Photos accepts, mirroring core/upload.go supportedFormats.
# Everything else Watermelon stores in the node (.watermelon_manifest.sqlite,
# .watermelon/*.lock, .aae adjustment sidecars) is deliberately not scanned.
MEDIA_EXTS=(
	avif bmp gif heic heif ico jpg jpeg png tif tiff webp
	cr2 cr3 nef arw orf raf rw2 pef sr2 dng
	3gp 3g2 asf avi divx m2t m2ts m4v mkv mmv
	mod mov mp4 mpg mpeg mts tod wmv ts webm
)

# One find expression for media files, shared by the scan and the date pass so
# the two can never disagree about what they are looking at.
MEDIA_FIND=(-iname "*.${MEDIA_EXTS[0]}")
for _ext in "${MEDIA_EXTS[@]:1}"; do
	MEDIA_FIND+=(-o -iname "*.$_ext")
done
unset _ext

# scan_repo <outfile>
# Emits "size<TAB>mtime<TAB>relative/path" for every media file in SRC_DIR.
scan_repo() {
	local out=$1

	find "$SRC_DIR" -type f \( "${MEDIA_FIND[@]}" \) -printf '%s\t%T@\t%P\n' |
		LC_ALL=C sort -t$'\t' -k3 >"$out.part"
	mv "$out.part" "$out"
}

# Files already present with the exact same size and mtime during the previous
# scan, and not uploaded yet. This is the stability gate: a file that shows up
# for the first time, or that is still growing, waits for the next interval.
select_settled() {
	comm -12 \
		<(LC_ALL=C sort "$PREVIOUS") \
		<(LC_ALL=C sort "$CURRENT") |
		LC_ALL=C sort -t$'\t' -k3 |
		cut -f3 |
		awk -F'\t' -v done="$LEDGER" '
			BEGIN { while ((getline line < done) > 0) seen[line] = 1 }
			!($0 in seen) { print }
		'
}

# With deletion on, the ledger is the thing that can fill the disk: it is what
# hides a path from the upload, so a file that was uploaded while deletion was
# off - or that Watermelon sends again after it was deleted - would never be
# looked at and would sit there until the node refused new files. Releasing those
# paths puts them back through the normal gate: gotohp checks Google, sees the
# file already there, and deletes the local copy. Nothing is removed here; only
# the bookkeeping is, so a photo can still never be lost to this step.
release_uploaded_again() {
	[[ $DELETE_AFTER_UPLOAD == true ]] || return 0
	[[ -s $LEDGER && -s $CURRENT ]] || return 0

	local released tmp
	released=$(LC_ALL=C awk -F'\t' 'NR == FNR { onDisk[$3] = 1; next } ($0 in onDisk) { n++ } END { print n + 0 }' \
		"$CURRENT" "$LEDGER")
	((released > 0)) || return 0

	tmp=$(mktemp "$STATE_DIR/ledger.XXXXXX") || return 0
	LC_ALL=C awk -F'\t' 'NR == FNR { onDisk[$3] = 1; next } !($0 in onDisk)' "$CURRENT" "$LEDGER" >"$tmp" &&
		mv -f "$tmp" "$LEDGER" || rm -f "$tmp"

	log "released $released already-uploaded file(s) that are on disk again; they are checked and removed once Google confirms them"
	return 0
}

upload() {
	local -a cmd=(
		"$GOTOHP_BIN" upload
		--config "$GOTOHP_CONFIG"
		--no-tui
		--threads "$THREADS"
		--log-level "$LOG_LEVEL"
	)

	[[ -n ${ACCOUNT_FOR_RUN:-} ]] && cmd+=(--account "$ACCOUNT_FOR_RUN")
	[[ $PAIR_LIVE_PHOTOS == true ]] && cmd+=(--pair-live-photos)
	[[ $DELETE_AFTER_UPLOAD == true ]] && cmd+=(--delete)
	[[ $SAVER == true ]] && cmd+=(--saver)
	[[ $USE_QUOTA == true ]] && cmd+=(--use-quota)
	[[ $FORCE_UPLOAD == true ]] && cmd+=(--force)
	[[ $DISABLE_FILTER == true ]] && cmd+=(--disable-filter)
	[[ $DATE_FROM_FILENAME == true ]] && cmd+=(--date-from-filename)
	[[ -n $EXCLUDE_PATTERN ]] && cmd+=(--exclude "$EXCLUDE_PATTERN")
	[[ -n $ALBUM ]] && cmd+=(--album "$ALBUM")

	# gotohp-cli rejects these unless pairing is on, so they are dropped rather
	# than handed over to fail the whole batch.
	if [[ $PAIR_LIVE_PHOTOS == true ]]; then
		[[ $UPLOAD_INCOMPLETE_LIVE == true ]] && cmd+=(--upload-incomplete-live-photos)
		[[ $UPDATE_EXISTING_TO_LIVE == true ]] && cmd+=(--update-existing-photos-to-live)
		[[ $IGNORE_APPLE_METADATA == true ]] && cmd+=(--ignore-apple-metadata)
	fi

	# Wrapped rather than trusted: see UPLOAD_TIMEOUT. timeout(1) is util-linux,
	# the same package flock comes from, and the relay still works without it.
	local -a limiter=()
	if ((UPLOAD_TIMEOUT > 0)) && command -v timeout >/dev/null 2>&1; then
		limiter=(timeout --kill-after=60s "$UPLOAD_TIMEOUT")
	fi

	# Paths come from the scan relative to SRC_DIR, and gotohp-cli stats every
	# path it is handed. The service runs with no working directory, so a relative
	# path resolved against / and the whole batch was rejected as an invalid
	# upload path before a single file was read - an empty last-run.json and a
	# "batch failed" with no reason. Absolute paths make the upload independent
	# of wherever the unit happens to start.
	local -a absolute=()
	local path
	for path in "$@"; do
		if [[ $path == /* ]]; then
			absolute+=("$path")
		else
			absolute+=("$SRC_DIR/$path")
		fi
	done

	# Captured with || rather than from an if: the status of an if with no else
	# branch is 0 even when its condition failed, which would report every
	# failed upload as a success.
	local rc=0
	"${limiter[@]}" "${cmd[@]}" -- "${absolute[@]}" >"$LAST_RESULT" 2>>"$GOTOHP_LOG" || rc=$?
	if ((rc == 124 || rc == 137)); then
		warn "gotohp did not finish in ${UPLOAD_TIMEOUT}s and was stopped; what it was working on stays pending"
	fi
	return "$rc"
}

mark_uploaded() {
	printf '%s\n' "$@" >>"$LEDGER"
}

# Keep the gotohp result of something that failed, so the reason is still
# readable after the next invocation overwrites last-run.json.
note_failure() {
	{
		printf '=== %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1"
		cat "$LAST_RESULT" 2>/dev/null || true
		# The CLI explains itself on stderr, which goes to its own log. Without
		# these lines the dashboard could only ever say "a batch failed" and
		# never why, which is exactly the question this file exists to answer.
		tail -n 4 "$GOTOHP_LOG" 2>/dev/null | sed -e 's/^/    /'
		printf '\n'
	} >>"$FAILURES_LOG"
}

# gotohp dates an upload from the file's mtime (core/upload.go), and SFTP does
# not reliably carry the capture time over. A node that arrived stamped with the
# transfer time would put the whole library under "today" in Google Photos, so
# mtime is corrected from the date stored in the file itself before the scan.
# The stability gate below then works on the corrected value, which is what makes
# the upload date stable rather than the arrival order.
normalize_dates() {
	[[ $NORMALIZE_DATES == true ]] || return 0
	[[ $DRY_RUN != true ]] || return 0

	local helper=${MEDIA_DATE_HELPER:-} candidate
	if [[ -z $helper ]]; then
		for candidate in "$(dirname -- "${BASH_SOURCE[0]}")/media-date.py" \
			/usr/local/bin/gotohp-media-date; do
			if [[ -r $candidate ]]; then
				helper=$candidate
				break
			fi
		done
	fi
	if [[ -z $helper ]]; then
		warn "no media-date helper; uploads keep the mtime they arrived with"
		return 0
	fi
	if ! command -v python3 >/dev/null 2>&1; then
		warn "python3 is missing; uploads keep the mtime they arrived with"
		return 0
	fi

	# Only files that have not been uploaded: already sent files keep whatever
	# date they were sent with, and a large library does not get re-read.
	local summary
	summary=$(
		find "$SRC_DIR" -type f \( "${MEDIA_FIND[@]}" \) -print0 2>/dev/null |
			awk -v RS='\0' -v ORS='\0' -v root="$SRC_DIR/" -v done="$LEDGER" '
				BEGIN { while ((getline line < done) > 0) seen[line] = 1 }
				{
					rel = substr($0, length(root) + 1)
					if (!(rel in seen)) print $0
				}
			' |
			python3 "$helper" 2>&1 >/dev/null
	) || summary=""
	[[ -n $summary ]] && log "$summary"
	return 0
}

# Nothing is scanned outside the window either: a run that will not upload has
# no business hashing a library, and this keeps the box idle all day.
if outside_window; then
	log "outside the backup window $RUN_WINDOW (UTC); nothing to do"
	write_activity waiting 0 0 "" "outside the backup window $RUN_WINDOW UTC" 0
	exit 0
fi

normalize_dates
write_activity scanning 0 0 "" "scanning the node"
scan_repo "$CURRENT"
total_media=$(wc -l <"$CURRENT" | tr -d ' ')

# Before the stability gate, so a released path settles and uploads in this same
# run when it has been sitting there all along.
release_uploaded_again

if [[ ! -f $PREVIOUS ]]; then
	log "first run: found $total_media media file(s); nothing is uploaded until the next pass confirms they are complete"
	mv "$CURRENT" "$PREVIOUS"
	write_activity idle 0 "$total_media" "" "first run: waiting for a second scan" 0
	exit 0
fi

select_settled >"$ELIGIBLE"
settled=$(wc -l <"$ELIGIBLE" | tr -d ' ')

if ((settled == 0)); then
	log "$total_media media file(s) in the node, nothing new and complete to upload"
	mv "$CURRENT" "$PREVIOUS"
	write_activity idle 0 "$total_media" "" "nothing new to upload" 0
	exit 0
fi

log "$settled file(s) waiting for upload"

if [[ $DRY_RUN == true ]]; then
	log "DRY_RUN: would upload in batches of $BATCH_SIZE, first 10:"
	sed -n '1,10p' "$ELIGIBLE"
	write_activity idle 0 "$settled" "" "dry run: $settled file(s) would be uploaded" 0
	exit 0
fi

mapfile -t files <"$ELIGIBLE"

# A path can leave the node between the scan that listed it and the upload that
# would read it: Watermelon's own cleanup, or its phone-side delete, does this.
# gotohp-cli stats every argument and aborts the whole batch on the first
# missing one, so one vanished file used to fail 199 good ones and end the run
# red. Nothing can be uploaded from a path that is not there, so it is dropped
# here, said out loud once, and not counted as pending.
still_there=()
for path in "${files[@]+"${files[@]}"}"; do
	if [[ -f $SRC_DIR/$path ]]; then
		still_there+=("$path")
	else
		log "dropped '$path': it left the node before it could be uploaded"
	fi
done
files=("${still_there[@]+"${still_there[@]}"}")
if ((${#files[@]} == 0)); then
	log "every file that was waiting left the node before the upload; nothing to do"
	mv "$CURRENT" "$PREVIOUS"
	write_activity idle 0 0 "" "nothing to upload: the files left the node first" 0
	exit 0
fi

# The node has to be able to accept the next file Watermelon sends. Checked
# after the scan so an idle run never trips it, and before the first upload so a
# full disk is one clear message rather than every file failing for its own
# reason.
check_disk_room() {
	local free_mb
	free_mb=$(df -Pm "$SRC_DIR" 2>/dev/null | awk 'NR == 2 { print $4 }') || free_mb=""
	[[ $free_mb =~ ^[0-9]+$ ]] || return 0
	((free_mb < MIN_FREE_MB)) || return 0

	if [[ $DELETE_AFTER_UPLOAD == true ]]; then
		warn "only ${free_mb} MB free on the node; uploading frees space as each file is confirmed"
		return 0
	fi
	die "only ${free_mb} MB free on the node and nothing is set to free it; turn on DELETE_AFTER_UPLOAD or add space before it refuses new files"
}

# Try the same batch again after a pause. Returns non-zero when the attempt was
# the last one, so the caller can keep the files and end the run.
retry_batch() {
	local attempt=$1
	shift

	local delay=$((NETWORK_RETRY_DELAY * attempt))
	if ((delay > 0)); then
		warn "retrying the batch in ${delay}s (attempt $attempt of $NETWORK_RETRIES)"
		write_activity uploading "$uploaded" "$pending" "" "batch failed; retrying in ${delay}s" null "$batch_index" "$batches"
		sleep "$delay"
	fi
	upload "$@"
}

check_disk_room

# A top-level folder can belong to a different Google account, so three phones
# can share this box and each land in its own library. Folders are uploaded one
# group after another, never together, so a night's run never has two accounts
# competing for the same connection.
account_for() {
	local folder=${1%%/*} entry
	[[ -n $ACCOUNT_MAP ]] || return 0
	local IFS=,
	for entry in $ACCOUNT_MAP; do
		if [[ ${entry%%=*} == "$folder" ]]; then
			printf '%s' "${entry#*=}"
			return 0
		fi
	done
	return 0
}

run_group() {
	local group_account=$1
	shift
	local -a group=("$@")
	local -a batch=()
	local -a probe_failed=()
	local offset probe probe_count probe_ok path recovered attempt

	ACCOUNT_FOR_RUN=$group_account

	for ((offset = 0; offset < ${#group[@]}; offset += BATCH_SIZE)); do
		batch=("${group[@]:offset:BATCH_SIZE}")
		batch_index=$((batch_index + 1))

		if upload "${batch[@]}"; then
			mark_uploaded "${batch[@]}"
			uploaded=$((uploaded + ${#batch[@]}))
			log "batch of ${#batch[@]} uploaded (${uploaded}/${settled} this run)"
			write_activity uploading "$uploaded" "$pending" "${batch[0]}" "uploading" null "$batch_index" "$batches"
			continue
		fi

		log "batch of ${#batch[@]} reported failures; isolating the files that cause them"

		# Probe a few files on their own. If not one of them can upload, the account
		# or the network is the problem rather than these files, so nothing is
		# blamed and the whole batch stays pending for the next run.
		probe_count=${#batch[@]}
		if ((probe_count > 3)); then
			probe_count=3
		fi
		probe_ok=0
		probe_failed=()

		for ((probe = 0; probe < probe_count; probe++)); do
			if [[ ! -f $SRC_DIR/${batch[$probe]} ]]; then
				log "dropped '${batch[$probe]}': it left the node before it could be uploaded"
				continue
			fi
			if upload "${batch[$probe]}"; then
				mark_uploaded "${batch[$probe]}"
				uploaded=$((uploaded + 1))
				probe_ok=$((probe_ok + 1))
				write_activity uploading "$uploaded" "$pending" "${batch[$probe]}" "uploading" null "$batch_index" "$batches"
			else
				probe_failed+=("${batch[$probe]}")
				note_failure "${batch[$probe]}"
			fi
		done

		if ((probe_ok == 0)); then
			# Nothing in the batch can go through, which is what a blip looks like.
			# Pause and hand it over once more before blaming the account.
			recovered=false
			for ((attempt = 1; attempt <= NETWORK_RETRIES; attempt++)); do
				if retry_batch "$attempt" "${batch[@]}"; then
					recovered=true
					break
				fi
			done

			if [[ $recovered == true ]]; then
				mark_uploaded "${batch[@]}"
				uploaded=$((uploaded + ${#batch[@]}))
				log "batch of ${#batch[@]} uploaded after a retry ($((uploaded))/${settled} this run)"
				write_activity uploading "$uploaded" "$pending" "${batch[0]}" "uploading" null "$batch_index" "$batches"
				continue
			fi

			warn "gotohp could not upload any file in this batch; keeping all ${#batch[@]} file(s) and treating it as an account or network problem"
			note_failure "batch of ${#batch[@]}"
			network_suspect=true
			pending=$((pending + ${#batch[@]}))
			break
		fi

		for path in ${probe_failed[@]+"${probe_failed[@]}"}; do
			warn "'$path' failed on its own; kept for the next run"
			pending=$((pending + 1))
		done

		for path in "${batch[@]:probe_count}"; do
			if [[ ! -f $SRC_DIR/$path ]]; then
				log "dropped '$path': it left the node before it could be uploaded"
				continue
			fi
			write_activity uploading "$uploaded" "$pending" "$path" "uploading" null "$batch_index" "$batches"
			if upload "$path"; then
				mark_uploaded "$path"
				uploaded=$((uploaded + 1))
				write_activity uploading "$uploaded" "$pending" "$path" "uploading" null "$batch_index" "$batches"
			else
				note_failure "$path"
				warn "'$path' failed on its own; kept for the next run"
				pending=$((pending + 1))
			fi
			done
	done
}

uploaded=0
pending=0
network_suspect=false
batch_index=0

# One group per Google account, in the order the folders first appear, with the
# unmapped folders last. Each group is a separate gotohp invocation carrying its
# own --account, so a run can fill three libraries without ever uploading two at
# once.
declare -A group_by_account=()
declare -a group_order=()
total_batches=0
for path in "${files[@]}"; do
	routed=$(account_for "$path")
	key=${routed:-${ACCOUNT:-__default__}}
	if [[ -z ${group_by_account[$key]+x} ]]; then
		group_order+=("$key")
		group_by_account[$key]=""
	fi
	group_by_account[$key]+="$path"$'\n'
done
for key in "${group_order[@]}"; do
	group_count=$(printf '%s' "${group_by_account[$key]}" | grep -c . || true)
	total_batches=$((total_batches + (group_count + BATCH_SIZE - 1) / BATCH_SIZE))
done
batches=$total_batches
write_activity uploading 0 "$settled" "" "uploading ${#files[@]} file(s) in $batches batch(es)" null 0 "$batches"

for key in "${group_order[@]}"; do
	mapfile -t group_files <<<"${group_by_account[$key]%$'\n'}"
	group_account=""
	[[ $key != __default__ ]] && group_account=$key
	if [[ -n $group_account ]]; then
		log "${#group_files[@]} file(s) for $group_account"
	fi
	run_group "$group_account" "${group_files[@]}"
	# A batch where nothing at all could upload means the account or the line is
	# down; the next account would fail the same way, so the run stops here.
	[[ $network_suspect == true ]] && break
done

mv "$CURRENT" "$PREVIOUS"

log "done: uploaded $uploaded, still pending $pending"

if [[ $network_suspect == true ]]; then
	warn "stopped early: every file in the batch failed. Check the account and the network; see $FAILURES_LOG"
	write_activity error "$uploaded" "$pending" "" "every file in the batch failed: is the Google account still connected?" 1 "$batch_index" "$batches"
	exit 1
fi
if ((pending > 0)); then
	write_activity error "$uploaded" "$pending" "" "$pending file(s) could not upload and stay pending" 1 "$batch_index" "$batches"
	exit 1
fi
write_activity idle "$uploaded" 0 "" "uploaded $uploaded file(s)" 0 "$batch_index" "$batches"
