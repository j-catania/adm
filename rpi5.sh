#!/usr/bin/env bash
# ==============================================================================
# Script d'installation idempotent pour Raspberry Pi 5 (4 Go, microSD) — v3
# Auto-mise à jour depuis : https://github.com/j-catania/adm
# Stack : Raspberry Pi OS 64-bit + Home Assistant (Docker) + Zigbee +
#         log2ram + swap 2 Go + RetroArch + ES-DE + NetherSX2 (note)
#         + PiVPN (WireGuard) avec clients Mylene et Julien + QR codes shell
# ==============================================================================

set -u
set -o pipefail

# ------------------------------------------------------------------------------
# 0. Auto-mise à jour depuis GitHub (comparaison SHA-256)
# ------------------------------------------------------------------------------
REPO_RAW_URL="${REPO_RAW_URL:-https://raw.githubusercontent.com/j-catania/adm/main/$(basename "$0")}"
SCRIPT_PATH="$(realpath "$0" 2>/dev/null || echo "$0")"

self_update() {
    # Évite une boucle infinie si le script vient déjà de se relancer
    if [ "${SKIP_SELF_UPDATE:-0}" = "1" ]; then
        return 0
    fi

    if ! command -v curl >/dev/null 2>&1 || ! command -v sha256sum >/dev/null 2>&1; then
        echo "[WARN] curl ou sha256sum absent : vérification de mise à jour ignorée."
        return 0
    fi

    local tmp_file
    tmp_file="$(mktemp)"

    echo "[INFO] Vérification de la dernière version sur ${REPO_RAW_URL}..."
    if curl -fsSL --connect-timeout 5 "${REPO_RAW_URL}" -o "${tmp_file}"; then
        # Vérification basique que le fichier téléchargé est bien un script shell
        if head -n 1 "${tmp_file}" | grep -q "^#!"; then
            local local_hash remote_hash
            local_hash="$(sha256sum "${SCRIPT_PATH}" | awk '{print $1}')"
            remote_hash="$(sha256sum "${tmp_file}" | awk '{print $1}')"

            if [ "${local_hash}" != "${remote_hash}" ]; then
                echo "[INFO] Nouvelle version détectée !"
                echo "       Hash local  : ${local_hash}"
                echo "       Hash distant: ${remote_hash}"
                echo "[INFO] Remplacement et relance du script..."
                chmod +x "${tmp_file}"
                mv "${tmp_file}" "${SCRIPT_PATH}"
                SKIP_SELF_UPDATE=1 exec "${SCRIPT_PATH}" "$@"
            else
                echo "[OK]   Le script est déjà à jour (hash: ${local_hash:0:12}...)."
                rm -f "${tmp_file}"
            fi
        else
            echo "[WARN] Le fichier distant ne semble pas être un script valide. Ignoré."
            rm -f "${tmp_file}"
        fi
    else
        echo "[WARN] Impossible de joindre le dépôt GitHub (hors ligne ou fichier/branche différent). Exécution de la version locale."
        rm -f "${tmp_file}"
    fi
}

self_update "$@"

# ------------------------------------------------------------------------------
# 1. Configuration et journalisation (logs)
# ------------------------------------------------------------------------------
LOG_FILE="${PWD}/install_rpi5_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -a "${LOG_FILE}") 2>&1

TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME="$(eval echo "~${TARGET_USER}")"
HA_DIR="/opt/homeassistant"
ROMS_DIR="${TARGET_HOME}/ROMs"
APPS_DIR="${TARGET_HOME}/Applications"
VPN_USERS=("Mylene" "Julien")

# Couleurs (si terminal interactif)
if [ -t 1 ]; then
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    RED='\033[0;31m'
    BLUE='\033[0;34m'
    NC='\033[0m'
else
    GREEN='' YELLOW='' RED='' BLUE='' NC=''
fi

log_info()  { echo -e "${BLUE}[INFO]${NC} $(date '+%H:%M:%S') - $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}   $(date '+%H:%M:%S') - $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $(date '+%H:%M:%S') - $*"; }
log_err()   { echo -e "${RED}[ERR]${NC}  $(date '+%H:%M:%S') - $*"; }

trap 'log_err "Erreur inattendue à la ligne $LINENO. Consulte le log : ${LOG_FILE}"' ERR

# ------------------------------------------------------------------------------
# 2. Vérifications préalables
# ------------------------------------------------------------------------------
if [ "${EUID}" -ne 0 ]; then
    log_err "Ce script doit être exécuté avec sudo : sudo bash $0"
    exit 1
fi

ARCH="$(uname -m)"
log_info "Début de l'installation v3 (utilisateur cible: ${TARGET_USER}, arch: ${ARCH})"
log_info "Fichier de log : ${LOG_FILE}"

if [ "${ARCH}" != "aarch64" ]; then
    log_warn "Architecture détectée : ${ARCH} (recommandé : aarch64 / 64-bit). Certaines étapes ARM64 peuvent être ignorées."
fi

# ------------------------------------------------------------------------------
# 3. Mise à jour du système et outils de base
# ------------------------------------------------------------------------------
log_info "Mise à jour des paquets système..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y && apt-get upgrade -y
apt-get install -y \
    ca-certificates \
    curl \
    gnupg \
    lsb-release \
    git \
    wget \
    unzip \
    usbutils \
    jq \
    qrencode \
    fuse \
    libfuse2 || log_warn "Certains paquets optionnels (ex: libfuse2) n'ont pas pu être installés."
log_ok "Paquets de base à jour."

# ------------------------------------------------------------------------------
# 4. Optimisation microSD : Swap à 2 Go
# ------------------------------------------------------------------------------
log_info "Configuration du swap à 2048 Mo..."
if [ -f /etc/dphys-swapfile ]; then
    CURRENT_SWAP="$(grep -E '^CONF_SWAPSIZE=' /etc/dphys-swapfile | cut -d'=' -f2 || echo '')"
    if [ "${CURRENT_SWAP}" != "2048" ]; then
        sed -i 's/^#*CONF_SWAPSIZE=.*/CONF_SWAPSIZE=2048/' /etc/dphys-swapfile
        dphys-swapfile swapoff || true
        dphys-swapfile setup
        dphys-swapfile swapon
        log_ok "Swap configuré à 2048 Mo."
    else
        log_ok "Swap déjà configuré à 2048 Mo."
    fi
else
    log_warn "/etc/dphys-swapfile introuvable (peut-être zram ou swap systemd déjà actif)."
fi

# ------------------------------------------------------------------------------
# 5. Optimisation microSD : log2ram
# ------------------------------------------------------------------------------
log_info "Vérification / installation de log2ram..."
if command -v log2ram >/dev/null 2>&1 || [ -d /etc/log2ram.conf ] || [ -f /etc/log2ram.conf ]; then
    log_ok "log2ram est déjà installé."
else
    TMP_L2R="/tmp/log2ram"
    rm -rf "${TMP_L2R}"
    if git clone --depth 1 https://github.com/azlux/log2ram.git "${TMP_L2R}"; then
        chmod +x "${TMP_L2R}/install.sh"
        (cd "${TMP_L2R}" && ./install.sh) || log_warn "Échec de l'installation de log2ram (non bloquant)."
        rm -rf "${TMP_L2R}"
        log_ok "log2ram installé (effectif après redémarrage)."
    else
        log_warn "Impossible de cloner log2ram (non bloquant)."
    fi
fi

# ------------------------------------------------------------------------------
# 6. Installation de Docker & Docker Compose
# ------------------------------------------------------------------------------
log_info "Vérification / installation de Docker..."
if command -v docker >/dev/null 2>&1; then
    log_ok "Docker est déjà installé ($(docker --version))."
else
    curl -fsSL https://get.docker.com | sh
    log_ok "Docker installé."
fi

if ! id -nG "${TARGET_USER}" | grep -qw "docker"; then
    usermod -aG docker "${TARGET_USER}"
    log_ok "Utilisateur ${TARGET_USER} ajouté au groupe docker."
fi

systemctl enable --now docker
log_ok "Service Docker actif."

# ------------------------------------------------------------------------------
# 7. Déploiement de Home Assistant (Docker) + config optimisée microSD
# ------------------------------------------------------------------------------
log_info "Préparation de Home Assistant dans ${HA_DIR}..."
mkdir -p "${HA_DIR}/config"
mkdir -p "${HA_DIR}/mosquitto/config" "${HA_DIR}/mosquitto/data" "${HA_DIR}/mosquitto/log"
mkdir -p "${HA_DIR}/zigbee2mqtt/data"

HA_CONF="${HA_DIR}/config/configuration.yaml"
if [ ! -f "${HA_CONF}" ]; then
    cat <<'EOF' > "${HA_CONF}"
# Configuration de base Home Assistant
default_config:

# Réduction des écritures sur carte microSD
recorder:
  commit_interval: 30
  purge_keep_days: 7
EOF
    log_ok "configuration.yaml créé avec optimisation recorder microSD."
else
    log_ok "configuration.yaml existant conservé."
fi

COMPOSE_FILE="${HA_DIR}/docker-compose.yml"
if [ ! -f "${COMPOSE_FILE}" ]; then
    cat <<'EOF' > "${COMPOSE_FILE}"
services:
  homeassistant:
    container_name: homeassistant
    image: ghcr.io/home-assistant/home-assistant:stable
    volumes:
      - ./config:/config
      - /etc/localtime:/etc/localtime:ro
      - /run/dbus:/run/dbus:ro
    restart: unless-stopped
    privileged: true
    network_mode: host

  # Décommentez les deux services ci-dessous si vous préférez Zigbee2MQTT à ZHA
  # mosquitto:
  #   container_name: mosquitto
  #   image: eclipse-mosquitto:2
  #   restart: unless-stopped
  #   volumes:
  #     - ./mosquitto/config:/mosquitto/config
  #     - ./mosquitto/data:/mosquitto/data
  #     - ./mosquitto/log:/mosquitto/log
  #   ports:
  #     - "1883:1883"
  #     - "9001:9001"
  #
  # zigbee2mqtt:
  #   container_name: zigbee2mqtt
  #   image: koenkk/zigbee2mqtt
  #   restart: unless-stopped
  #   depends_on:
  #     - mosquitto
  #   volumes:
  #     - ./zigbee2mqtt/data:/app/data
  #     - /run/udev:/run/udev:ro
  #   devices:
  #     # Remplacez par le chemin exact de votre clé USB (/dev/serial/by-id/...)
  #     - /dev/ttyUSB0:/dev/ttyUSB0
  #   ports:
  #     - "8080:8080"
  #   environment:
  #     - TZ=Europe/Paris
EOF
    log_ok "docker-compose.yml créé dans ${HA_DIR}."
else
    log_ok "docker-compose.yml existant conservé."
fi

log_info "Démarrage du conteneur Home Assistant..."
(cd "${HA_DIR}" && docker compose up -d)
log_ok "Home Assistant lancé (accessible sur http://<IP-du-Pi>:8123)."

# ------------------------------------------------------------------------------
# 8. Installation Rétrogaming : RetroArch + dossiers ROMs
# ------------------------------------------------------------------------------
log_info "Installation de RetroArch et des dépendances audio/manettes..."
apt-get install -y retroarch || log_warn "Impossible d'installer retroarch via apt."

mkdir -p "${ROMS_DIR}/ps2" "${ROMS_DIR}/psx" "${ROMS_DIR}/n64" "${ROMS_DIR}/snes" "${ROMS_DIR}/megadrive" "${ROMS_DIR}/gba"
mkdir -p "${APPS_DIR}"
chown -R "${TARGET_USER}:${TARGET_USER}" "${ROMS_DIR}" "${APPS_DIR}"
log_ok "Dossiers ROMs et Applications prêts dans ${TARGET_HOME}."

# ------------------------------------------------------------------------------
# 9. Téléchargement d'ES-DE (EmulationStation Desktop Edition) - Optionnel/Auto
# ------------------------------------------------------------------------------
ESDE_BIN="${APPS_DIR}/ES-DE.AppImage"
if [ "${ARCH}" = "aarch64" ]; then
    if [ -f "${ESDE_BIN}" ]; then
        log_ok "ES-DE AppImage est déjà présent : ${ESDE_BIN}"
    else
        log_info "Tentative de téléchargement d'ES-DE (ARM64 AppImage)..."
        ESDE_URL="https://gitlab.com/es-de/emulationstation-de/-/raw/master/es-de_aarch64.AppImage"
        if wget -q --show-progress -O "${ESDE_BIN}.tmp" "${ESDE_URL}"; then
            mv "${ESDE_BIN}.tmp" "${ESDE_BIN}"
            chmod +x "${ESDE_BIN}"
            chown "${TARGET_USER}:${TARGET_USER}" "${ESDE_BIN}"
            log_ok "ES-DE téléchargé dans ${ESDE_BIN}."
        else
            rm -f "${ESDE_BIN}.tmp"
            log_warn "Téléchargement auto d'ES-DE impossible (lien changé). Télécharge-le manuellement depuis https://es-de.org/"
        fi
    fi
fi

# ------------------------------------------------------------------------------
# 10. Installation de PiVPN (WireGuard) + clients Mylene & Julien + QR codes
# ------------------------------------------------------------------------------
log_info "Vérification / installation de PiVPN (WireGuard)..."
if command -v pivpn >/dev/null 2>&1; then
    log_ok "PiVPN est déjà installé."
else
    log_info "Lancement de l'installateur interactif PiVPN..."
    log_warn "Choisis 'WireGuard' pendant l'assistant PiVPN (et ton IP/nom de domaine DNS)."
    curl -L https://install.pivpn.io | bash
fi

if command -v pivpn >/dev/null 2>&1; then
    for vpn_user in "${VPN_USERS[@]}"; do
        if pivpn -l 2>/dev/null | grep -qw "${vpn_user}"; then
            log_ok "Le client PiVPN '${vpn_user}' existe déjà."
        else
            log_info "Création du client PiVPN '${vpn_user}'..."
            pivpn -a -n "${vpn_user}" || log_warn "Impossible de créer le client '${vpn_user}'."
        fi
    done

    echo ""
    echo "=================================================================="
    log_info "QR codes WireGuard pour Mylene et Julien :"
    echo "=================================================================="
    for vpn_user in "${VPN_USERS[@]}"; do
        echo ""
        echo ">>> QR Code pour : ${vpn_user} <<<"
        pivpn -qr "${vpn_user}" || log_warn "Impossible d'afficher le QR code pour '${vpn_user}'."
        echo ""
    done
    log_info "Tu peux réafficher un QR code à tout moment avec : pivpn -qr Mylene  (ou Julien)"
else
    log_warn "PiVPN n'est pas disponible (installation annulée ou échouée). Relance le script pour réessayer."
fi

# ------------------------------------------------------------------------------
# 11. Détection informative des clés USB Zigbee branchées
# ------------------------------------------------------------------------------
log_info "Recherche de clés USB série (Zigbee)..."
if [ -d /dev/serial/by-id ]; then
    ls -l /dev/serial/by-id || true
else
    log_warn "Aucune clé USB Zigbee détectée dans /dev/serial/by-id pour l'instant."
fi

# ------------------------------------------------------------------------------
# Résumé final
# ------------------------------------------------------------------------------
echo ""
echo "=================================================================="
log_ok "Installation v3 terminée !"
echo "  - Log complet        : ${LOG_FILE}"
echo "  - Home Assistant     : http://$(hostname -I | awk '{print $1}'):8123"
echo "  - Dossier HA/Docker  : ${HA_DIR}"
echo "  - Dossier ROMs       : ${ROMS_DIR}"
echo "  - ES-DE AppImage     : ${ESDE_BIN}"
echo "  - PiVPN (WireGuard)  : Clients configurés -> ${VPN_USERS[*]}"
echo "  - Réafficher QR code : pivpn -qr Mylene  |  pivpn -qr Julien"
echo "  - Conseillé          : Redémarre le Pi ('sudo reboot') pour activer"
echo "                         log2ram et le groupe docker."
echo "=================================================================="