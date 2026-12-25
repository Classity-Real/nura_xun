#!/bin/sh
# Configure the system language, timezone, and keyboard layout.
#
#   ./build/set-locale.sh [ROOT] [LOCALE] [TIMEZONE] [LAYOUT]
#
# Defaults: US English (en_US.UTF-8) and US keyboard layout (us).
# The timezone is kept separate from language/keyboard selection.
#
# Used by image creation (ROOT=<image rootfs>) and on an installed tablet:
#   sh build/set-locale.sh / en_US.UTF-8 <existing-timezone> us
set -eu
ROOT=${1:-/}
LOC=${2:-en_US.UTF-8}
TZ_NAME=${3:-America/Sao_Paulo}
LAYOUT=${4:-us}
ROOT=${ROOT%/}                 # "/" vira "", para os caminhos abaixo
LANG_SHORT=${LOC%%.*}          # pt_BR
LANG_BASE=${LANG_SHORT%%_*}    # pt

# System language for login shells and desktop sessions.
cat >"$ROOT/etc/locale.conf" <<EOF
LANG=$LOC
LC_ALL=$LOC
LANGUAGE=$LANG_SHORT:$LANG_BASE
EOF
cat >"$ROOT/etc/environment" <<EOF
LANG=$LOC
LC_ALL=$LOC
EOF
# Alpine uses OpenRC rather than systemd-vconsole, but startxfce4 --wayland
# reads KEYMAP from /etc/vconsole.conf via awk to choose XKB_DEFAULT_LAYOUT.
cat >"$ROOT/etc/vconsole.conf" <<EOF
KEYMAP=$LAYOUT
EOF

# Fuso horário
if [ -e "$ROOT/usr/share/zoneinfo/$TZ_NAME" ]; then
	ln -sf "/usr/share/zoneinfo/$TZ_NAME" "$ROOT/etc/localtime"
	echo "$TZ_NAME" >"$ROOT/etc/timezone"
else
	echo "aviso: fuso $TZ_NAME não encontrado (pacote tzdata?)" >&2
fi

# Default XKB keyboard layout in the system dconf database.
mkdir -p "$ROOT/etc/dconf/db/local.d"
cat >"$ROOT/etc/dconf/db/local.d/10-locale" <<EOF
# Gerado por build/set-locale.sh: teclado padrão "$LAYOUT"
[org/gnome/desktop/input-sources]
sources=[('xkb', '$LAYOUT')]
mru-sources=[('xkb', '$LAYOUT')]
EOF

# User language preference in AccountsService (used by display managers)
ACC=$ROOT/var/lib/AccountsService/users/xun
if [ -f "$ACC" ]; then
	if grep -q '^Language=' "$ACC"; then
		sed -i "s/^Language=.*/Language=$LOC/" "$ACC"
	else
		sed -i "/^\[User\]/a Language=$LOC" "$ACC"
	fi
fi

# No sistema rodando: recompila o dconf e acerta o teclado da sessão atual
if [ -z "$ROOT" ]; then
	command -v dconf >/dev/null && dconf update
	# As configurações do usuário vencem as do sistema; troca só se ainda
	# estiver com o padrão antigo (pinyin), para não desfazer escolha sua.
	if id xun >/dev/null 2>&1 && command -v gsettings >/dev/null; then
		su xun -s /bin/sh -c "
			cur=\$(dbus-run-session gsettings get org.gnome.desktop.input-sources sources 2>/dev/null)
			case \"\$cur\" in *libpinyin*|'')
				dbus-run-session gsettings set org.gnome.desktop.input-sources sources \"[('xkb', '$LAYOUT')]\"
				dbus-run-session gsettings set org.gnome.desktop.input-sources mru-sources \"[('xkb', '$LAYOUT')]\" ;;
			esac" 2>/dev/null || true
	fi
	echo "Language: $LOC; timezone: $TZ_NAME; keyboard: $LAYOUT. Reboot to apply."
fi
