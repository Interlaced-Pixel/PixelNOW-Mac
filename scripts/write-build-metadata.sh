#!/bin/sh

set -eu

metadata_path="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/PixelNOWBuildMetadata.plist"
metadata_directory=$(dirname "$metadata_path")

git_hash=$(/usr/bin/git -C "${SRCROOT:?}" rev-parse --short=8 HEAD 2>/dev/null || true)
if [ -z "$git_hash" ]; then
	metadata_location="${SRCROOT}/.git"
	if [ -f "$metadata_location" ]; then
		metadata_reference=$(/bin/cat "$metadata_location")
		case "$metadata_reference" in
			"gitdir: "/*) metadata_location=${metadata_reference#gitdir: } ;;
			"gitdir: "*) metadata_location="${SRCROOT}/${metadata_reference#gitdir: }" ;;
		esac
	fi
	head_contents=$(/bin/cat "$metadata_location/HEAD" 2>/dev/null || true)
	case "$head_contents" in
		"ref: "*)
			head_reference=${head_contents#ref: }
			if [ -r "$metadata_location/$head_reference" ]; then
				git_hash=$(/usr/bin/cut -c 1-8 "$metadata_location/$head_reference")
			elif [ -r "$metadata_location/packed-refs" ]; then
				git_hash=$(/usr/bin/awk -v reference="$head_reference" '$2 == reference { print substr($1, 1, 8); exit }' "$metadata_location/packed-refs")
			fi
			;;
		*) git_hash=$(/usr/bin/printf '%s' "$head_contents" | /usr/bin/cut -c 1-8) ;;
	esac
fi
git_hash=${git_hash:-Unavailable}
build_date=$(/bin/date -u '+%Y-%m-%d %H:%M UTC')

/bin/mkdir -p "$metadata_directory"
/bin/cat > "$metadata_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>gitHash</key>
	<string>${git_hash}</string>
	<key>buildDate</key>
	<string>${build_date}</string>
</dict>
</plist>
EOF
