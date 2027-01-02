# CLAUDE.md — Kontekst projektu dla Claude Code

## Co to jest

Interaktywny TUI installer Alpine Linux w Bashu. Cel: boot z Alpine Linux Live ISO (Extended), sklonowac repo, `./install.sh` — i dostac dzialajacy desktop KDE Plasma, GNOME, XFCE, Sway lub niri.

Alpine Linux to:
- **musl libc** (nie glibc)
- **OpenRC** init system (nie systemd, nie dinit)
- **apk** package manager
- **Minimalistyczny** — najlzejsza dystrybucja z pelnym desktop support
- **Open-source GPU drivers only** (brak NVIDIA proprietary)

## Architektura

### Model: outer process + chroot

1. Wizard TUI -> konfiguracja
2. Partycjonowanie dysku (opcjonalnie LUKS)
3. `apk --root --initdb` -> instalacja bazowa
4. `chroot` -> konfiguracja wewnatrz
5. Kernel + bootloader + desktop + uzytkownicy
6. Finalizacja

### Struktura plikow

```
install.sh              — Entry point, parsowanie argumentow, orchestracja
configure.sh            — Wrapper: exec install.sh --configure

lib/
├── protection.sh       — Guard: sprawdza $_ALPINE_INSTALLER
├── constants.sh        — Stale, sciezki, CONFIG_VARS[]
├── logging.sh          — elog/einfo/ewarn/eerror/die/die_trace
├── utils.sh            — try() (text fallback, LIVE_OUTPUT), checkpoint_*/validate/migrate, sync_clock (best effort, nigdy przez try), cleanup_target_disk, infer_config_from_partition
├── resume.sh           — Wznowienie: skan dysków, przeliczenie nazw partycji, wybór dysku w kreatorze --resume
├── dialog.sh           — Wrapper gum/dialog/whiptail, primitives, wizard runner, bundled gum extraction
├── config.sh           — config_save/load/set/get/dump/diff (${VAR@Q}), validate_config()
├── hardware.sh         — detect_cpu/gpu(multi-GPU/hybrid)/disks/esp/installed_oses, detect_asus_rog, detect_bluetooth/fingerprint/thunderbolt/sensors/webcam/wwan, serialize/deserialize_detected_oses, get_hardware_summary()
├── disk.sh             — Dwufazowe: plan -> execute, mount/unmount, LUKS, shrink helpers (disk_plan_shrink via sfdisk -N)
├── bootstrap.sh        — apk --root --initdb, apk_install, apk_update, enable_community_repo, enable_testing_repo
├── chroot.sh           — Manual bind mounts, plain chroot, DNS copy
├── system.sh           — timezone, hostname, keymap, fstab, mkinitfs, networking (NetworkManager+OpenRC), users (shadow+doas), finalize (OpenRC services)
├── bootloader.sh       — GRUB only (grub-mkconfig); systemd-boot niedostepny (brak systemd na Alpine)
├── desktop.sh          — KDE/GNOME/XFCE/Sway/niri, SDDM/GDM/LightDM/greetd, PipeWire, elogind, GPU drivers, extras
├── swap.sh             — zram (OpenRC init script), swap partition
├── hooks.sh            — maybe_exec 'before_X' / 'after_X'
└── preset.sh           — preset_export/import (hardware overlay)

tui/
├── welcome.sh          — Prerequisites (root, UEFI, siec)
├── preset_load.sh      — skip/file/browse
├── hw_detect.sh        — detect_all_hardware + summary
├── disk_select.sh      — dysk + scheme (auto/dual-boot/manual) + _shrink_wizard()
├── filesystem_select.sh — ext4/btrfs/xfs + LUKS encryption
├── swap_config.sh      — zram/partition/none
├── network_config.sh   — hostname
├── locale_config.sh    — timezone + keymap
├── bootloader_select.sh — GRUB (jedyna opcja, bez ekranu wyboru)
├── kernel_select.sh    — lts/edge
├── gpu_config.sh       — AMD(radv)/Intel(anv)/NVIDIA(nouveau) — all open-source
├── desktop_config.sh   — KDE/GNOME/XFCE/Sway/niri/none + apps + flatpak/printing/bluetooth
├── user_config.sh      — root pwd, user, grupy, SSH
├── extra_packages.sh   — checklist (extras + conditional hw items + niri/hyprland) + wolne pole apk packages
├── preset_save.sh      — eksport
├── summary.sh          — validate_config + podsumowanie + YES + countdown
└── progress.sh         — resume detection + infobox/live output + fazowa instalacja

data/
├── gpu_database.sh     — GPU recommendation + microcode packages
├── dialogrc            — Dark TUI theme (loaded by DIALOGRC in init_dialog)
└── gum.tar.gz          — Bundled gum v0.17.0 binary (static ELF x86-64, ~4.5 MB)

presets/                — desktop-amd.conf, desktop-intel.conf, desktop-nvidia-open.conf
hooks/                  — *.sh.example
```

### Kluczowe moduly

#### lib/bootstrap.sh
- `apk --root ${MOUNTPOINT} --initdb` do instalacji bazowej (zamiast chimera-bootstrap)
- `apk_install()` — wrapper na `apk add` w chroot
- `apk_install_if_available()` — sprawdza dostepnosc w repo
- `enable_community_repo()` / `enable_testing_repo()` — zarzadzanie repozytoriami

#### lib/system.sh — wielofunkcyjny modul
- `kernel_install()` — `apk add linux-lts` lub `linux-stable` (wybor "edge"; do v3.22 paczka nazywa sie `linux-edge`) + linux-firmware + microcode + `mkinitfs`
- `install_networking()` — NetworkManager + `rc-update add networkmanager default`
- `system_create_users()` — shadow (useradd), doas (nie sudo), SSH
- `generate_fstab()` — manualna generacja (Alpine nie ma genfstab)
- `system_finalize()` — wlaczanie PELNEGO zestawu uslug OpenRC (apk --initdb NIE populuje runlevels): sysinit (devfs/dmesg/cgroups/hwdrivers), boot (modules/sysctl/hostname/bootmisc/hwclock/seedrng/fsck/root/localmount/swap/syslog), default (netmount/local/acpid/crond), shutdown. `_setup_device_manager` — zawsze eudev (udev/udev-trigger/udev-settle, mdev usuniety), bo NetworkManager bez udev nie rusza karty sieciowej

#### lib/bootloader.sh
- Linia jadra: `modules=...,<fs> rootfstype=<fs>`, a przy LUKS `cryptroot=UUID=... cryptdm=cryptroot`. Initramfs Alpine nie czyta `/etc/crypttab`; bez tego system nie wstaje
- **Hibernacja:** initramfs Alpine szuka zapisanej sesji tylko tam, gdzie wskazuje `resume=` (zna `UUID` i `LABEL`, nie `PARTUUID`). Bez niego elogind odpowiada `CanHibernate: yes`, po czym pada z „Invalid argument”, a uśpienie z pominięciem elogind gubi sesję (zmierzone 31.12.2026, Alpine 3.25, elogind 255). `noresume` elogind czyta i wtedy hibernacji nie proponuje. `_hibernation_param` daje `resume=UUID=` partycji wymiany bez LUKS, a w każdym innym układzie `noresume`
- **`swapon` z busyboksa zostawia na dysku sesję, którą start pominął**, i po cichu nie włącza wymiany. Następny start z `resume=` obudziłby ją na zmienionym dysku. Dlatego razem z `resume=` idzie `util-linux-misc`: jego `swapon` ją usuwa
- GRUB only: `grub grub-efi efibootmgr` + `grub-install --target=x86_64-efi` + `grub-mkconfig -o /boot/grub/grub.cfg`
- ESP zawsze montowany w `/boot/efi`
- Wsparcie LUKS i dual-boot (os-prober)

#### lib/desktop.sh — 6 srodowisk
- **KDE Plasma**: plasma-desktop + sddm + elogind
- **GNOME**: gnome-shell + gdm + elogind
- **XFCE**: xfce4 + lightdm + elogind
- **Sway**: sway + greetd + waybar + wofi + foot
- **niri**: niri + niri-portalsconf + greetd + waybar + fuzzel + foot
- **none**: bez desktopu (console only)
- Wspolne: PipeWire + elogind + GPU drivers (mesa-vulkan-*)

### Konwencje (identyczne jak w Gentoo/Chimera/Void/NixOS)

- Ekrany TUI: `screen_*()` zwracaja 0=next, 1=back, 2=abort
- `try` — interaktywne recovery na bledach, text fallback bez dialog, `LIVE_OUTPUT=1` via tee
- Checkpointy — wznowienie po awarii, `checkpoint_validate` weryfikuje artefakty, `checkpoint_migrate_to_target` przenosi na dysk docelowy
- `cleanup_target_disk` — odmontowuje partycje i swap przed partycjonowaniem
- `--resume` — `try_resume_from_disk` (`lib/resume.sh`): 0 = config + checkpointy, 1 = tylko checkpointy (odczyt z systemu), 2 = nic, 3 = bez odpowiedzi (`RESUME_PROBLEM`); zasady w „Wznowienie”
- `infer_config_from_partition` — odczytuje konfiguracje z fstab, hostname, localtime, conf.d, crypttab
- `${VAR@Q}` — bezpieczny quoting w configach
- `(( var++ )) || true` — pod set -e
- `_ALPINE_INSTALLER` — guard w protection.sh
- `chroot_exec` — wrapper na plain chroot

### Roznice vs Chimera i inne installery

| | Alpine | Chimera | Gentoo | NixOS |
|---|--------|---------|--------|-------|
| Bootstrap | apk --root --initdb | chimera-bootstrap | stage3 + emerge | nixos-install |
| Pkg mgr | apk add | apk add | emerge | deklaratywny (nix) |
| Init | OpenRC (rc-update) | dinit (dinitctl) | systemd/OpenRC | systemd |
| Kernel | apk add linux-lts | apk add linux-lts | genkernel/dist-kernel | nixos-generate-config |
| Initramfs | mkinitfs | update-initramfs | dracut/genkernel | nixos-generate-config |
| Bootloader | grub-mkconfig | update-grub | grub-mkconfig | systemd-boot |
| Users | shadow + doas | useradd + doas | useradd + sudo | deklaratywne |
| GPU | open-source only | open-source only | proprietary OK | proprietary OK |
| Session | elogind | Turnstile | systemd-logind | systemd-logind |
| Service mgmt | rc-update add | dinitctl enable | systemctl/rc-update | deklaratywne |
| Desktopy | 6 (KDE/GNOME/XFCE/Sway/niri/none) | 2 (KDE/GNOME) | 2 (KDE/GNOME) | 2 (KDE/GNOME) |

### Alpine Linux specyfika

- `rc-update add <service> default` — wlaczanie uslug w runlevel default
- `rc-update add <service> boot` — wlaczanie uslug w runlevel boot
- `rc-update add <service> sysinit` — wlaczanie uslug w runlevel sysinit
- `doas` zamiast `sudo` — konfiguracja w `/etc/doas.d/wheel.conf`
- `mkinitfs` — generowanie initramfs (Alpine-specyficzny)
- `grub-mkconfig -o /boot/grub/grub.cfg` — regeneracja konfiguracji GRUB
- `elogind` — session manager (zamiast systemd-logind i Turnstile)
- `greetd` — login manager dla Sway/niri (lekka alternatywa dla SDDM/GDM)
- `eudev` — device manager (zamiast systemd-udevd)
- `shadow` — pelne useradd/chpasswd (busybox wersje sa ograniczone)
- Brak init system choice — zawsze OpenRC
- Brak CPU march flags — binarne paczki, nie kompilowane
- `linux-lts` / `linux-stable` (do v3.22 `linux-edge`) — dwa warianty kernela
- `/etc/apk/repositories` — konfiguracja repozytoriow (main, community, testing)

### niri support

niri dostepny w Alpine `community` repo od v3.23 (edge od wczesniej). Pakiety:
- `niri` — compositor (5.1 MB pkg, 12.4 MB installed)
- `niri-portalsconf` — xdg-desktop-portal configuration

Instalacja w desktop.sh: `_install_niri()` + greetd + waybar + fuzzel + mako + foot + xdg-desktop-portal-gnome.

Takze dostepne jako dodatkowy compositor z extra_packages.sh (ENABLE_NIRI flag).

### gum TUI backend

Third TUI backend alongside `dialog` and `whiptail`. Static binary bundled as `data/gum.tar.gz` (gum v0.17.0, ~4.5 MB). Zero network dependencies.

- `_extract_bundled_gum()` extracts to a new `mktemp -d` directory of this run, `remove_bundled_gum` deletes it on exit. Never a fixed path under `/tmp`: root would run what another user put there (void#47)
- It is called by the shell function `gum()`, `PATH` stays as it was: anybody can read the name of the directory, and in the chroot or once it is deleted that name is free, so a directory made under it would come first for every command
- The copy in `/usr/local/bin` of the installed system (`system_finalize`) always comes out of `data/gum.tar.gz`, never from a file found under `/tmp`
- Detection priority: gum > dialog > whiptail. Opt-out: `GUM_BACKEND=0`
- Desc→tag mapping via parallel arrays (gum 0.17.0 `--label-delimiter` is broken)
- Phantom ESC detection: `EPOCHREALTIME` with 150ms threshold, 3 retries then text fallback
- Terminal response handling: `COLORFGBG="15;0"`, `stty -echo`, `_gum_drain_tty()`

### Hybrid GPU detection

`detect_gpu()` scans ALL GPUs from `lspci -nn` (not just `head -1`). Classification:
- NVIDIA = always dGPU; Intel = always iGPU; AMD — if NVIDIA also present then iGPU, otherwise single
- PCI slot heuristic: bus `00` = iGPU, `01+` = dGPU
- When 2 GPUs: `HYBRID_GPU=yes`, `IGPU_*`, `DGPU_*` set
- Alpine uses open-source GPU drivers only — no PRIME offload config needed

### Peripheral detection

6 detection functions in `lib/hardware.sh`, called from `detect_all_hardware()`:
- `detect_bluetooth()` — `/sys/class/bluetooth/hci*`
- `detect_fingerprint()` — USB vendor IDs (06cb, 27c6, 147e, 138a, 04f3)
- `detect_thunderbolt()` — sysfs + lspci
- `detect_sensors()` — IIO sysfs
- `detect_webcam()` — `/sys/class/video4linux/video*/name`
- `detect_wwan()` — `lspci -nnd 8086:7360`

### CONFIG_VARS

```
DESKTOP_ENV, TARGET_DISK, PARTITION_SCHEME, FILESYSTEM, BTRFS_SUBVOLUMES
LUKS_ENABLED, LUKS_PARTITION, SWAP_TYPE, SWAP_SIZE_MIB
HOSTNAME, LOCALE, TIMEZONE, KEYMAP, KERNEL_TYPE, BOOTLOADER_TYPE
GPU_VENDOR, GPU_DEVICE_ID, GPU_DEVICE_NAME, GPU_DRIVER
HYBRID_GPU, IGPU_VENDOR, IGPU_DEVICE_NAME, DGPU_VENDOR, DGPU_DEVICE_NAME
DESKTOP_EXTRAS, ENABLE_FLATPAK, ENABLE_PRINTING, ENABLE_BLUETOOTH, ENABLE_SSH
BLUETOOTH_DETECTED, FINGERPRINT_DETECTED, ENABLE_FINGERPRINT
THUNDERBOLT_DETECTED, ENABLE_THUNDERBOLT, SENSORS_DETECTED, ENABLE_SENSORS
WEBCAM_DETECTED, WWAN_DETECTED, ENABLE_WWAN
ROOT_PASSWORD_HASH, USERNAME, USER_PASSWORD_HASH, USER_GROUPS
ENABLE_HYPRLAND, ENABLE_NIRI, ENABLE_GAMING, EXTRA_PACKAGES
ESP_PARTITION, ESP_REUSE, ROOT_PARTITION, SWAP_PARTITION
WINDOWS_DETECTED, LINUX_DETECTED, DETECTED_OSES_SERIALIZED
SHRINK_PARTITION, SHRINK_PARTITION_FSTYPE, SHRINK_NEW_SIZE_MIB
ALPINE_MIRROR
```

## Kreator, btrfs i dysk — pułapki

- **`mount` pyta udev, co jest na partycji** (util-linux 2.42): zaraz po `mkfs` na partycji, ktora udev znal jako pusta, konczyl sie "wrong fs type",
  12 razy na 12 na nosniku NixOS (02.01.2027, ext4 i xfs). Dlatego `disk_execute_plan` konczy sie `udevadm settle`.
- **Wpis w tablicy partycji jest ucinany dopiero, gdy system plikow naprawde sie zmniejszyl** (void#47): `disk_plan_shrink` odczytuje rozmiar po kazdym zmniejszeniu, nieudanego kroku zmniejszania nie da sie pominac (`DISK_CRITICAL`, `TRY_NO_CONTINUE=1` w `try`), a btrfs dostaje numer urzadzenia (`<devid>:<rozmiar>`), bo sam rozmiar dotyczy pierwszego, czyli byc moze innego dysku.
- **Zmniejszac wolno tylko partycje wybranego dysku** (`_partition_number`): `/dev/md2` i `vg-root2` tez koncza sie cyfra, a ucieta zostalaby partycja 2.
- **Przeskok presetu staje na `screen_user_config`**, gdy brakuje czegoś z `ACCOUNT_VARS` (`lib/constants.sh`), a potem idzie na podsumowanie. Wstecz z tego ekranu kończy przeskok.
- **Droga wstecz omija `screen_preset_save`** (`run_wizard`): „No” wracało tam na podsumowanie z błędami. Samo Esc nie wystarcza, bo whiptail 0.52.24 go nie obsługuje. Kody `dialog_yesno`: „No” 1, Esc 128 (gum) albo 255 (dialog).
- **Ekran nie może zgubić wartości z presetu:** zaznaczenia i podpowiedzi bierz ze zmiennej, nie ze stałej.
- **gum dzieli `--selected` po przecinkach** — w opisach poprzedza je `\,`.
- **`dialog_text`, nigdy `echo -e`**: `lsblk` pisze znaki sterujące etykiety jako `\x1b`, a `echo -e` robił z nich prawdziwe: obcy dysk mógł wyczyścić ekran nad pytaniem o ERASE.
- **Nieudany `read` z `/dev/tty` to nie odpowiedź**: zniknął terminal. Bez tego lista pytała w kółko, a pole brało swoją podpowiedź.
- **`has_network` to ping albo port 443 serwera**, bez curl i TLS: zegar jest ustawiany później.
- **Błąd zapisu ESP zatrzymuje instalację** (`_sync_esp`). Dalej szła do końca i zapisywała `finalize`, po którym `--resume` odmawia, a system nie startował. musl mówi "I/O error", glibc "Input/output error".
- **`before_disks` rusza po pytaniach o gotowy system, tuż przed `disk_execute_plan`**, nigdy przy `--resume` i na sucho. Wcześniej hak czyszczący dysk kasował system, zanim padło `ERASE`.
- **Root zamontowany przed startem:** najpierw odmontowane ESP, potem `--make-rprivate`. Odcięcie z zamontowanym ESP zostawia jego kopię w usługach nośnika na zawsze (zmierzone w dwóch przestrzeniach nazw).
- **`BTRFS_SUBVOLUMES`: brak zmiennej = układ domyślny (uzupełnia `config_load`), jawnie pusta = bez subwolumenów.** `mount_filesystems` rozpoznaje istniejące `@` i zapisuje je jako `@:/`. O położenie roota pytaj tylko `btrfs_root_on_subvolume()` (`lib/utils.sh`). Chroot dostaje wynik `config_save`, nie kopię `CONFIG_FILE` sprzed partycjonowania.
- **Czekanie na węzły jest w pętli `disk_execute_plan`, zaraz po `sfdisk`**, nie po niej: `mkfs` to następna pozycja tej samej listy. `/dev/mapper/*` jest pomijane, bo kontener otwiera się później; czekana jest `LUKS_PARTITION`.
- **Dual-boot: numeru nowej partycji nigdy nie wyliczaj.** `sfdisk --append` bierze pierwszy wolny, więc przy partycjach 1, 2, 4 tworzy 3, a „liczba + 1” i „ostatnia z listy” wskazują 4, czyli cudze dane. `_disk_resolve_appended_root` porównuje tablicę partycji sprzed i po podziale (`sfdisk --dump`, nie `lsblk`: udev czyta tablicę ponownie i jądro na chwilę gubi partycje) i przerywa, gdy nowa nie jest dokładnie jedna; LUKS i `mkfs` trafiają do planu dopiero potem. Pilnuje tego `tests/test_dualboot_partition.sh` (prawdziwy `sfdisk` na obrazie w pliku).
- **`screen_disk_select` po wyborze schematu robi `unset` partycji roota i zmniejszania:** partycja, której skasowania użytkownik nie potwierdził słowem `ERASE`, zostawała w `ROOT_PARTITION` i po wyborze „new” była formatowana.

### Wznowienie (`lib/resume.sh`)

- **Jeden instalator naraz** (`take_lock` w `install.sh`, gentoo#28): `/run/alpine-installer.pid` z numerem procesu, brany przed logiem i czymkolwiek innym. Numer po zabitym (`kill -9`) nie blokuje, bo liczy się tylko żywy proces `install.sh`. Plik zostaje pusty, nie znika: na nim `flock` rozstrzyga dwa jednoczesne starty. Bez blokady idą `--help` i `--dry-run`, który ma własny log `…-dry-run.log`. Pułapka wyjścia zdejmuje tylko montowania tego procesu (`_CHROOT_MOUNTED`, `_TARGET_MOUNTED`).
- **`--resume` nigdy nie partycjonuje ani nie formatuje** (`_KEEP_DISK` w `tui/progress.sh`): montuje albo kończy komunikatem. Brak punktu `disks`, nieudane montowanie i „nic nie znaleziono” to powody do zatrzymania, nie do nowej instalacji.
- **Gotowego systemu nie wolno nadpisać po cichu.** `--install` zagląda na to, co ma skasować (`_finished_systems`, także gdy nic nie jest zamontowane: na końcu instalacji dysk jest odmontowany przed ostatnim oknem), i wymaga wpisania ERASE; z `--non-interactive` się zatrzymuje. Zamknięta partycja szyfrowana, nieaktywny LVM, root nie do zamontowania i dysk, którego nie da się obejrzeć, liczą się jako „nie da się wykluczyć”. Dual-boot w wolne miejsce pyta tylko o ukończony system. Kreator pyta o ERASE sam. Schemat ręczny niczego nie formatuje, więc nie rusza roota, na którym jest jakikolwiek plik (`_refuse_used_root`, drugi raz po zamontowaniu). Znakiem ukończonego systemu jest punkt kontrolny w /tmp: system używany od dawna mógł go już stracić. `system_finalize` nie kasuje punktów ani konfiguracji: przerwanie w tym miejscu zostawiałoby gotowy system bez śladu. Konfiguracja (hashe) znika dopiero po punkcie `finalize`.
- **Nazwy partycji z zapisanej konfiguracji są nieaktualne po restarcie.** `rebase_on_found_partition` przelicza je od partycji, na której leżą dane. Na tym samym dysku tożsamością jest numer partycji; ESP albo swap na innym dysku tylko po UUID (fstab albo `ESP_UUID`/`SWAP_UUID`), inaczej stop. `ROOT_UUID` mówi, czyja jest konfiguracja.
- **Punkty kontrolne w `/tmp` na dysku to jeszcze nie przerwana instalacja:** ukończony system też je ma (`finalize` = pomijany), tak samo system, z którego uruchomiono instalator. Czytane jest tylko to, co należy do roota i nie jest dowiązaniem.
- **Konfiguracja i preset to dane, nie kod.** `--install` bez `--config` czyta plik o stałej nazwie z `/tmp`, który może podłożyć każdy, a `config_load` go wczytuje jako powłokę. Dlatego przechodzą tylko linie, których wartość jest zwykłym tekstem (`_config_plain_lines`), a jedna zła odrzuca cały plik.
- **Preset nie ma hashy haseł, chyba że ktoś o nie poprosi** (`preset_export <plik> with-passwords`, decyzja z 31.12.2026), a wczytany bez nich zeruje hasła z sesji: należą do innego użytkownika. `--install` pyta wtedy o konto przed podziałem dysku (`require_account`): inaczej do systemu nikt by się nie zalogował.
- **Zwykły tekst też potrafi się wykonać później** (`_config_values_fit`): bash liczy `a[$(…)]` w `[[ x -le 0 ]]`. Reszta wartości trafia do poleceń powłoki nowego systemu (`chroot_exec`), więc nie może mieć znaków, które powłoka rozumie. Nowa zmienna liczbowa idzie na listę liczb, a z wolnym tekstem na listę wyjątków. Test: `tests/test_config_values.sh`.
- **Plik o stałej nazwie z `/tmp` musi należeć do roota albo do osoby, która uruchomiła `sudo` lub `doas`** (`config_is_ours`, decyzja z 30.12.2026), i nikt inny nie może do niego pisać. Podany przez `--config` przechodzi zawsze. Po `su` nie wiadomo, kto pytał, więc trzeba podać `--config`.
- **Konfiguracja z dysku przy `--resume`:** `_is_plain_config` wpuszcza tylko linie `NAZWA='wartość'`, a plik, którego nie wziąłby `config_load` (`config_is_safe`), liczy się jako uszkodzony i ustawienia są odtwarzane z systemu.
- **Wybór innego dysku w kreatorze `--resume` = nowa instalacja na nim** (`resume_abandon`): stary dysk zostaje nietknięty, razem z punktami kontrolnymi. Ten sam dysk = wznowienie bez pytania o schemat (`_keep_resumed_disk`).
- **Kopia danych z dysku leży we własnym katalogu** (`_RESUME_DIR`), nie w `CHECKPOINT_DIR` z `/tmp`; zwykłe uruchomienie punkty z `/tmp` kasuje, bo nie mówią nic o wybranym dysku.
- `mount_filesystems` przerywa, gdy w `MOUNTPOINT` jest root innego dysku. `checkpoint_set` najpierw zrzuca dane na dysk (`sync -f`).
- **LUKS:** plan zawsze zakłada nowy kontener, a partycja LUKS albo LVM w dual-boocie wymaga `ERASE`. Otwarte `/dev/mapper/cryptroot` jest nasze tylko wtedy, gdy leży na zastępowanej partycji (`_mapping_is_ours`); zajęta nazwa zatrzymuje instalację przed pierwszym zapisem. Zamknięte kontenery `--resume` przeszukuje po podaniu hasła.
- **`bootstrap_install` opróżnia dysk docelowy**, a są tam już punkty kontrolne, konfiguracja i log. Idą na bok i wracają zaraz po sprzątaniu, przed bootstrapem, bo ta faza najbardziej zależy od sieci. Bez katalogu logu następny komunikat kończył instalację. Punkty faz od `bootstrap` w górę są kasowane (`checkpoint_drop_from`), a przed `rm -rf` nic nie może być zamontowane pod spodem.
- **„Nic nie znaleziono” wolno powiedzieć tylko wtedy, gdy naprawdę zajrzano wszędzie:** brak roota, `lsblk` albo `blkid`, partycja nie do zamontowania i zamknięty kontener mają własny komunikat (`RESUME_PROBLEM`, kod 3), bo tamten odsyła do nowej instalacji.
- **Na cudzą partycję zagląda się przez `mount_untouched` … `release_untouched`, nigdy przez `mount -o ro`** (void#56): montowanie do odczytu odtwarza dziennik ext4, xfs i btrfs, czyli zapisuje, a pod zahibernowanym systemem niszczy to jego pliki. Partycja jest tylko do odczytu aż do odmontowania, po Ctrl+C zwalnia ją `cleanup` (`UNTOUCHED_LIST`). Z dziennikiem montowana jest tylko nasza niedokończona instalacja (`_is_resumable`); punkty kontrolne stawia na miejsce `checkpoint_settle`, bo xfs trzyma je do pół minuty w dzienniku. Busybox nie ma `fsfreeze`, dlatego przy xfs instalator dociąga `util-linux-misc`.
- **Bez dziennika widać mniej, niż jest,** więc „nic tu nie ma” wymaga pustego dziennika (`journal_knows_more`): `--resume` pyta o niezamkniętą partycję, zanim powie, że nic nie znalazł, a tryb ręczny odmawia, zanim ją zamontuje.
- **xfs bez dziennika bywa nie do odczytania** (void#57): katalog z punktami kontrolnymi w połowie zmiany daje błąd, a nie „nie ma”. Dlatego `checkpoint_set` za każdym razem woła `checkpoint_settle`, a gdy mimo to katalogu nie da się otworzyć (`_is_half_written`), `--resume` pyta, czyja to partycja, i dopiero po „tak” odtwarza dziennik.
- **Odpowiedź `dialog_yesno` ma trzy wartości:** 0 tak, 1 nie, wyżej Esc, czyli „wstecz”. `&& x || y` i `if … else` robią z Esc „nie”: tak wyłączało się szyfrowanie. Nigdy w `$(…)`, okno rysuje na stdout. Funkcja, która pokazuje okno, oddaje wynik zmienną, nie przez stdout.
- **Wpis UEFI liczy się dopiero, gdy jest aktywny (`*`) i w `BootOrder`**, a na dysku z MBR `blkid` i `efibootmgr` piszą partycję inaczej (`_efi_entries_here`).
- **Czego dysk nie mówi, o to się pyta:** partycja swap dopiero po „tak”, chyba że na dysku nie ma niczego poza naszym rootem, ESP i swapem (`_disk_is_ours`; zaszyfrowany sąsiad nie ma nazwy, a swap ma), subwolumin spoza układu z pytaniem o punkt montowania (puste = zostaw), a brak swapu przed jego fazą to „nie wiadomo”, nie `none`. Inny system na tym samym dysku znaczy dual-boot (`scheme_from_neighbours`).
- **`apk` nie czeka na dysk, więc po odcięciu prądu naprawia `apk_repair_interrupted`** (void#57), wołane przy każdym wejściu w przerwaną instalację. Z pustym `/etc/apk/world` następne `apk add` albo `apk upgrade` usuwa cały system i kończy się kodem 0, dlatego lista ma kopię z ostatniego punktu kontrolnego (`WORLD_ON_TARGET`) i wraca przed pierwszym `apk`. Przy pustej bazie `apk audit` milczy, więc baza jest porównywana z listą. Uszkodzone pakiety instaluje od nowa `apk` z nośnika (`--root`), bo ten w środku może nie działać. Puste pliki w `/etc` z niedokończonej fazy znikają PRZED pierwszym `apk`, także te, których `apk` jeszcze nie zna: skrypt pakietu potrafi dopisać do takiego pliku linię, wtedy nikt już nie widzi, że był pusty (`mkinitfs`: obraz bez busyboksa, system nie wstał w maszynie).
- **`apk fix --reinstall` pomija z kodem 0 pakiet, którego tej wersji nie ma już w repozytorium** (sprawdzone na apk-tools 3.0.15): po nim drugi `apk audit`, a w razie potrzeby `apk upgrade`. Punkt kontrolny czeka na następną sekundę, bo czasy plików porównujemy w całych sekundach.
- **`apk audit --system` nie mówi wszystkiego:** milczy, gdy brakuje całego katalogu pakietu (porównujemy z wierszami `F:` bazy), a plik nie do odczytania oznacza literą `e`. Baza ucięta w środku wiersza zatrzymuje każde polecenie `apk` (kod 99), pusta nie.
- **Obraz startowy z pustej listy modułów powstaje bez sterowników i bez błędu.** `make_initramfs` robi przedtem `depmod`, a `check_initramfs` sprawdza w obrazie powłokę i sterownik systemu plików razem z modułami, których wymaga, dla tego jądra, do którego obraz należy. Pustego albo uciętego obrazu nie zgłosi `apk audit`, dlatego wznowienie zagląda do niego zawsze. `dm-crypt` dopiero po fazie bootloadera. Próba: `tests/e2e/apk-repair.sh` (Docker).
- **Po `useradd` i `chpasswd` przerwanych odcięciem prądu zostaje kopia `/etc/shadow` z hashami** (`shadow.cioXXXXXX`, w starszych wersjach `shadow+`) i blokada, przez którą `useradd` odmawia pracy. Sprząta je `_drop_account_leftovers`. Próba z prawdziwymi narzędziami: `tests/e2e/accounts.sh` (Docker).
- **Brak systemu na partycji znaczy, że naprawdę go nie ma.** Szuka się w każdym subwoluminie btrfs (`_os_releases`), nie według listy nazw. Czego nie da się przeczytać, jest w `UNREADABLE_PARTITIONS` i wymaga `ERASE`, jak LUKS.
  Próba na prawdziwych systemach plików, TYLKO w maszynie testowej i jako root: `tests/e2e/look.sh`.
- **`blkid` z busyboxa ignoruje `-s`/`-o`** i wypisuje całą linię z nazwą urządzenia. `ensure_dependencies` doinstalowuje prawdziwy, a `get_uuid` przyjmuje tylko sam identyfikator.
- **O zajętą nazwę kontenera pytaj przez `MAPPER_DIR`**, a test, który ładuje `lib/disk.sh`, ustawia własny katalog: komputer, na którym biegną testy, może mieć prawdziwy `/dev/mapper/cryptroot`.
- **Testy zaślepiają polecenia** (`lsblk`, `mount`, `findmnt`, `blkid`), nie funkcje instalatora, i w kodzie nie ma gałęzi „tylko dla testów”: osobna droga ukrywała błędy samego montowania.

- **Jak zamontowany jest ekran, mówi komputer, nie plik:** `screen_progress` zawsze woła `detect_umpc`, a `UMPC_*` są w `PRESET_HW_VARS`.
- **`apk info -q` wypisuje nazwy pakietów, a na liście `world` bywa nazwa, którą daje inny pakiet** (`udev` daje `eudev`). Czy taka nazwa jest zainstalowana, wie tylko `apk info -e`.
- **Bez terminala okna informacyjne są wypisywane** (`_nobody_to_see`), a pytania odpowiadają „wstecz”. Ostatnie okno jest jedno, w `run_post_install`, już po odmontowaniu dysku. Próbę na sucho we wszystkich układach dysku pilnuje `test_dry_run.sh`.

- **O wszystko pyta `_gum_ask`** (`lib/dialog.sh`): na czas okna wyłącza zamianę Entera na znak nowej linii (`stty -icrnl`), bo Enter wciśnięty przed narysowaniem okna przesuwał wybór w dół (void#54). Stan terminala wraca po każdym wyjściu, przy Ctrl-C przez `restore_terminal` w pułapce wyjścia. Klawisz w głównej powłoce czyta tylko `_gum_read_key` w podpowłoce: `read -s` przerwane przez Ctrl-C przywraca stan bez echa już po tej pułapce.

Testy: `bash tests/run_all.sh`; te zasady pilnuje `tests/test_preset_wizard.sh`.

### Nosnik Alpine to busybox i mdev (z pelnych instalacji w maszynie wirtualnej)

- `mount` z busyboksa nie zna `--types`/`--rbind` i nie laduje modulow systemow plikow: `ensure_dependencies` doinstalowuje `mount` i `umount` z util-linux, a `load_filesystem_modules` laduje moduly na starcie.
- Po kazdym zapisie tablicy partycji `_settle_mdev`: jadro uruchamia osobny `mdev` na kazde zdarzenie, bez kolejnosci, i wezly partycji znikaly z `/dev`.
- Wersja instalowanego systemu = wersja nosnika (`_live_branch`), nie stala w kodzie. Strefa czasowa sprawdzana w nowym systemie, bo nosnik nie ma `tzdata`.
- Pilnuja tego `test_preflight.sh`, `test_mdev_nodes.sh`, `test_boot_and_release.sh`, `test_empty_configs.sh`, a powtórzonej fazy kont `test_users.sh`.

## Jak dodawac opcje

1. Dodaj zmienna do `CONFIG_VARS[]` w `lib/constants.sh`
2. Dodaj ekran TUI lub rozszerz istniejacy
3. Dodaj logike w odpowiednim module lib/
4. Dodaj test
