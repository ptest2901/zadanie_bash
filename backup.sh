#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# === Wczytanie konfiguracji ===
KATALOG_SKRYPTU="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$KATALOG_SKRYPTU/konfiguracja.conf"

# === Funkcje logowania ===
wyznacz_id_okresu() {
  local jednostka="$1"
  local dlugosc="$2"

  # epoch w sekundach
  local teraz_epoch
  teraz_epoch="$(date +%s)"

  if [[ "$jednostka" == "miesiac" ]]; then
    local y m idx start_idx start_y start_m
    y="$(date +%Y)"
    m="$(date +%m)"
    idx=$((10#$y * 12 + 10#$m - 1))
    start_idx=$(( idx - (idx % dlugosc) ))
    start_y=$(( start_idx / 12 ))
    start_m=$(( start_idx % 12 + 1 ))
    printf "%04d-%02d" "$start_y" "$start_m"

  elif [[ "$jednostka" == "tydzien" ]]; then
    # bierzemy poniedziałek tego tygodnia, grupujemy co N tygodni
    local monday_epoch weeks_since start_weeks start_epoch
    monday_epoch="$(date -d "monday this week" +%s)"
    weeks_since=$(( monday_epoch / 604800 ))
    start_weeks=$(( weeks_since - (weeks_since % dlugosc) ))
    start_epoch=$(( start_weeks * 604800 ))
    date -d "@$start_epoch" +%G-week-%V

  elif [[ "$jednostka" == "dni" ]]; then
    local days_since start_days start_epoch
    days_since=$(( teraz_epoch / 86400 ))
    start_days=$(( days_since - (days_since % dlugosc) ))
    start_epoch=$(( start_days * 86400 ))
    date -d "@$start_epoch" +%F
  else
    echo "BLAD: OKRES_JEDNOSTKA musi byc: miesiac | tydzien | dni" >&2
    exit 2
  fi
}

loguj() {
  echo "$(date +"%F %T") $1" | tee -a "$PLIK_LOGU"
}

sprzatanie() {
  local kod="$?"
  rm -f "$PLIK_LOCK" 2>/dev/null || true
  rm -rf "${KATALOG_TYMCZASOWY:?}/"* 2>/dev/null || true
  loguj "Koniec skryptu. Kod wyjscia=$kod"
}
trap sprzatanie EXIT

# === Wyznaczenie okresu i pliku logu ===
ID_OKRESU="$(wyznacz_id_okresu "$OKRES_JEDNOSTKA" "$OKRES_DLUGOSC")"

mkdir -p "$KATALOG_LOGOW"
PLIK_LOGU="$KATALOG_LOGOW/${OKRES_JEDNOSTKA}_${ID_OKRESU}.log"

# === LOCK (wymóg: brak równoległych uruchomień) ===
if [[ -f "$PLIK_LOCK" ]]; then
  loguj "Zaniechanie: wykryto lock ($PLIK_LOCK). Skrypt juz dziala."
  exit 0
fi
echo "$$" > "$PLIK_LOCK"
loguj "START. PID=$$ OKRES=${OKRES_JEDNOSTKA}_${ID_OKRESU}"

# === Sprawdzenie / utworzenie katalogów (wymóg) ===
mkdir -p "$KATALOG_KOPII_BIEZACYCH" "$KATALOG_ARCHIWUM_LOKALNE" "$KATALOG_TYMCZASOWY"
mkdir -p "$KATALOG_ZDALNY_BAZA" "$KATALOG_ZDALNY_ARCHIWUM" || true

# === Sprawdzenie hosta zdalnego (ping + ssh) ===
if ping -c 1 -W 1 "$HOST_ZDALNY" >/dev/null 2>&1; then
  loguj "Host osiagnalny (ping): $HOST_ZDALNY"
else
  loguj "Zaniechanie: host nieosiagalny: $HOST_ZDALNY"
  exit 0
fi

WYSYLKA_MOZLIWA="tak"
if ! ssh -o BatchMode=yes -o ConnectTimeout=3 "$UZYTKOWNIK_ZDALNY@$HOST_ZDALNY" "echo OK" >/dev/null 2>&1; then
  loguj "Uwaga: SSH do $UZYTKOWNIK_ZDALNY@$HOST_ZDALNY nie dziala. Wysylka archiwow bedzie pominieta."
  WYSYLKA_MOZLIWA="nie"
fi

# === Spacje w nazwach (wymóg: zabezpieczyć) ===
if [[ "$POLITYKA_SPACJI" == "odmow" ]]; then
  for SRC in "${KATALOGI_ZRODLOWE[@]}"; do
    if [[ -d "$SRC" ]]; then
      if find "$SRC" -name "* *" -print -quit 2>/dev/null | grep -q .; then
        loguj "Zaniechanie: wykryto spacje w nazwach w zrodle: $SRC"
        exit 0
      fi
    fi
  done
fi

# === Sprawdzenie miejsca na dysku (wymóg) ===
# Szacujemy rozmiar katalogów źródłowych (du -sb), porównujemy z wolnym miejscem (df -B1)
SZAC_BYTES=0
for SRC in "${KATALOGI_ZRODLOWE[@]}"; do
  if [[ -d "$SRC" ]]; then
    BYTES="$(du -sb "$SRC" 2>/dev/null | awk '{print $1}' || echo 0)"
    SZAC_BYTES=$(( SZAC_BYTES + BYTES ))
  fi
done
DODATKOWE=$(( SZAC_BYTES * ZAPAS_MIEJSCA_PROC / 100 ))
WYMAGANE=$(( SZAC_BYTES + DODATKOWE ))
WOLNE="$(df -B1 "$KATALOG_PROJEKTU" | awk 'NR==2{print $4}')"

loguj "Miejsce: szacunek=${SZAC_BYTES}B, wymagane=${WYMAGANE}B, wolne=${WOLNE}B"
if (( WOLNE < WYMAGANE )); then
  loguj "Zaniechanie: za malo miejsca na dysku na kopie (wymagane > wolne)."
  exit 0
fi

# === Struktura bieżącego okresu (wymóg) ===
KATALOG_OKRESU="$KATALOG_KOPII_BIEZACYCH/${OKRES_JEDNOSTKA}_${ID_OKRESU}"
KATALOG_ZASOBOW="$KATALOG_OKRESU/zasoby_archiwalne"
KATALOG_REPO="$KATALOG_OKRESU/repozytoria"
mkdir -p "$KATALOG_ZASOBOW" "$KATALOG_REPO"
loguj "Katalog okresu: $KATALOG_OKRESU"

# === Lista i synchronizacja źródeł (wymóg: rsync różnicowo, git osobno) ===
loguj "Start: synchronizacja zrodel."

for SRC in "${KATALOGI_ZRODLOWE[@]}"; do
  if [[ ! -d "$SRC" ]]; then
    loguj "Pomijam (brak katalogu): $SRC"
    continue
  fi

  if [[ -d "$SRC/.git" ]]; then
    # źródło jest repo git -> klon do repozytoria/
    NAZWA="$(basename "$SRC")"
    DEST="$KATALOG_REPO/$NAZWA"
    if [[ ! -d "$DEST/.git" ]]; then
      loguj "Klonowanie repo (lokalne): $SRC -> $DEST"
      git clone "$SRC" "$DEST" >>"$PLIK_LOGU" 2>&1
    else
      loguj "Aktualizacja repo (lokalne): $DEST"
      git -C "$DEST" pull --ff-only >>"$PLIK_LOGU" 2>&1 || loguj "Uwaga: pull nie wyszedl ($DEST)"
    fi
  else
    # zwykły katalog -> rsync różnicowo
    NAZWA_BEZPIECZNA="$(echo "$SRC" | sed 's|/|_|g')"
    DEST="$KATALOG_ZASOBOW/$NAZWA_BEZPIECZNA"
    mkdir -p "$DEST"
    loguj "Rsync: $SRC -> $DEST"
    rsync -a --delete \
      --exclude-from="$PLIK_WYKLUCZEN" \
      --no-specials --no-devices \
      "$SRC/" "$DEST/" >>"$PLIK_LOGU" 2>&1
  fi
done

# dodatkowe repozytoria zdalne (SSH URL)
loguj "Start: repozytoria git z konfiguracji (URL)."
for REPO_URL in "${REPOZYTORIA_GIT[@]}"; do
  NAZWA="$(basename "$REPO_URL")"
  NAZWA="${NAZWA%.git}"
  DEST="$KATALOG_REPO/$NAZWA"

  if [[ ! -d "$DEST/.git" ]]; then
    loguj "Klonowanie repo (URL): $REPO_URL -> $DEST"
    git clone "$REPO_URL" "$DEST" >>"$PLIK_LOGU" 2>&1
  else
    loguj "Aktualizacja repo (URL): $DEST"
    git -C "$DEST" pull --ff-only >>"$PLIK_LOGU" 2>&1 || loguj "Uwaga: pull nie wyszedl ($DEST)"
  fi
done

# === Archiwizacja zamkniętych okresów (wymóg) ===
# Szukamy wszystkich katalogów okresów poza bieżącym, jeśli nie mają jeszcze archiwum -> pakujemy.
loguj "Start: archiwizacja zamknietych okresow."

for DIR in "$KATALOG_KOPII_BIEZACYCH"/*; do
  [[ -d "$DIR" ]] || continue

  NAZWA_OKRESU="$(basename "$DIR")"

  # pomiń bieżący okres
  if [[ "$DIR" == "$KATALOG_OKRESU" ]]; then
    continue
  fi

  ARCHIWUM="$KATALOG_ARCHIWUM_LOKALNE/backup_${NAZWA_OKRESU}.tar.gz"
  ZNACZNIK_WYSLANE="${ARCHIWUM}.wyslane"

  # 1) jeśli archiwum nie istnieje -> utwórz (kompresja archiwalnych danych)
  if [[ ! -f "$ARCHIWUM" ]]; then
    TMP_TAR="$KATALOG_TYMCZASOWY/backup_${NAZWA_OKRESU}.tar.gz"
    loguj "Tworzenie archiwum: $TMP_TAR"
    tar -czf "$TMP_TAR" -C "$KATALOG_KOPII_BIEZACYCH" "$NAZWA_OKRESU" >>"$PLIK_LOGU" 2>&1
    mv "$TMP_TAR" "$ARCHIWUM"
    loguj "Archiwum lokalne gotowe: $ARCHIWUM"
  else
    loguj "Archiwum juz istnieje: $ARCHIWUM"
  fi

  # 2) jeśli nie wysłane -> spróbuj wysłać
  if [[ "$WYSYLKA_MOZLIWA" == "tak" && ! -f "$ZNACZNIK_WYSLANE" ]]; then
    loguj "Wysylka archiwum na host: $HOST_ZDALNY"
    ssh "$UZYTKOWNIK_ZDALNY@$HOST_ZDALNY" "mkdir -p '$KATALOG_ZDALNY_ARCHIWUM'" >>"$PLIK_LOGU" 2>&1
    scp "$ARCHIWUM" "$UZYTKOWNIK_ZDALNY@$HOST_ZDALNY:$KATALOG_ZDALNY_ARCHIWUM/" >>"$PLIK_LOGU" 2>&1 \
      && touch "$ZNACZNIK_WYSLANE" \
      && loguj "Wysylka OK. Znacznik: $ZNACZNIK_WYSLANE" \
      || loguj "Uwaga: wysylka NIE wyszla (ponowi sie przy nastepnym uruchomieniu)."
  fi

  # 3) opcjonalnie usuń zamknięty okres po udanej wysyłce
  if [[ "$USUN_ZAMKNIETY_OKRES_PO_WYSLANIU" == "tak" && -f "$ZNACZNIK_WYSLANE" ]]; then
    loguj "Usuwam zamkniety okres (po wysylce): $DIR"
    rm -rf "$DIR"
  fi
done

loguj "GOTOWE."

