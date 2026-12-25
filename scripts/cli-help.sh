# Sourced by the package commands before they touch files or launch tools.
show_help() {
  local usage="$1"
  shift
  for arg do
    case "$arg" in
      -h|--help) printf 'Usage: %s%s\n' "$0" "$usage"; exit 0 ;;
    esac
  done
  if [ -z "$usage" ] && [ "$#" -ne 0 ]; then
    echo "Usage: $0" >&2
    exit 2
  fi
}
