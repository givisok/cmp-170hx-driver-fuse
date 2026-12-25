# CMP 170HX × 3 — эксплуатационная документация (Proxmox pve, 192.168.1.11)

Обновлено: 2026-11-29. Поддерживается вместе с агентом ZCode (память: proxmox-cmp170hx-cmpunlocker).

## Текущее рабочее состояние

> **Состояние на 2026-12-25.** Работает ядро **`7.0.14-36-z2p128g-pve`** (BAR1 128 GB, P2P), откатное —
> `7.0.14-32-z2p128g-pve`, сток `7.0.14-36-pve`. Пина `GRUB_TOP_LEVEL` больше нет, обновления хоста
> снова автоматические (`host-update.timer` 04:30, окно ребута 04:00–08:00). Параметры модуля даёт
> хук `/usr/local/sbin/nvidia-load-hook`, а не строка `options nvidia`. Таблица ниже — от 29.11 и
> местами устарела: текущее состояние — `host-update status`, описание комплекта и его истории —
> [update/README.md](update/README.md), отчёт об обновлении 25.12 —
> [../docs/host-update-20261225.md](../docs/host-update-20261225.md).


| Компонент | Значение |
|---|---|
| PVE | pve-manager **9.3.1** (обновлён 2026-11-29 вместе с ядром, без инцидентов). С 2026-11-30 обновления автоматические: `host-update` ([update/](update/README.md)) — таймер 04:30, apt-хук, ребут в окне 04:00–08:00 |
| Ядро (default) | **7.0.14-31-z2p-pve** — собственная сборка, грузится автоматически (при равном релизе суффикс `-z2p` ставит её выше стока). Далее в меню: сток `7.0.14-31-pve` (без quirk'а BAR1 — только как запасной), fallback **7.0.14-29-z2p-pve** (GRUB Advanced, модули на месте) |
| Драйвер | nvidia-open **615.71.09** userspace + модули cmpunlocker v0.5 с локальными патчами ([`cmpunlocker/LOCAL-CHANGES.md`](../cmpunlocker/LOCAL-CHANGES.md)) |
| Опции модуля | `/etc/modprobe.d/cmpunlocker-a100-ss.conf`: `options nvidia cmp_a100_ss=1 cmp_lmr=0x28b` — SS0/SS1 A100-карты + 80 GiB на CMP-паре |
| Карты | 2× CMP 170HX (`10de:20c2`, шины 05/06) + 1× CMP 170HX, перестращенная под A100 PCIe 80GB (`10de:20b5`, шина 09); все за PLX PEX8747 = **3× 81920 MiB** (79.3 GiB доступно программе), PCIe **Gen3 x16 / x16 / x8** |
| BAR1 | 3× **32GB**: CMP-паре — quirk'ом ядра 9902 ДО нумерации шины; A100-карте — `gen3.service` (BIOS не назначает её BAR'ы) |
| Сервисы | nvidia-persistenced.service, gen3.service, cmpunlocker-modules.timer (6ч); GPU-панель веб-морды — `/usr/local/sbin/pve-gpu-panel` (переустанавливается сама через apt-хук `99-pve-gpu-panel` после апгрейда pve-manager) |
| vLLM | CT **101** (qwen38fn, onboot=1) + CT 102 (hermes). После ребута хоста vLLM поднимается сам: 2026-11-29 от `reboot` до HTTP 200 — **5 мин 54 с** |

Проверка за 10 секунд:

```bash
cat /sys/module/nvidia/parameters/cmp_a100_ss                 # 1
nvidia-smi --query-gpu=index,name,memory.total,pcie.link.gen.current,pcie.link.width.current --format=csv
journalctl -b -k  | grep -E "BAR1 REBAR programmed|CMP BAR1: final size|A100 SS unlock|POST-WRITE SS0"
journalctl -b -u gen3.service; tail /var/log/gen3.log
cmpunlocker-kernel-modules --check
```

Ожидаемо: `cmp_a100_ss=1`; 3× 81920 MiB, Gen3 x16/x16/x8; `BAR1 REBAR programmed` ×2 (CMP-пара), `final size = 32768 MB` ×2;
`POST-WRITE SS0=0x88888888 SS1=0x00000008 … LMR=0x0000028b` ×2 и `A100 SS unlock SS0 …->0x88888888 SS1 …->0x00000008`;
в `gen3.log` — по строке `link 0000:0x:00.0 speed=Gen3 width=x…` на карту и `gen3-boot finished`.
Регистры напрямую: `python3 /root/a100-work/gpu_regs.py` (SS0/SS1/LMR всех трёх карт).

Лимит мощности A100-карты после ребута возвращает `host-update-postboot.service` (250 Вт); вручную: `nvidia-smi -i 0000:09:00.0 -pl 250`.

## Как всё устроено

1. **Ядро z2p** содержит два наших патча (в /root/kernel-p2p/pve-kernel/patches/kernel/):
   - `9901` — фикс ядра: расчёт PCI-окон мостов не учитывал выравнивание детей → картам молча не хватало адресного пространства;
   - `9902` — early-quirk: каждой CMP 170HX разворачивается REBAR на 32GB до нумерации шины.
   Без них (на стоковых ядрах) раздача BAR1 — лотерея загрузки: может быть 3/3, 2/3 или 1/3 карт.
2. **Драйверный bar1-патч — LOG-ONLY v3** (`/root/bar1-v3-logonly.patch`): НЕ ресайзит BAR (ресайз ломал quirk-раскладку, карта получала 0 МБ и умирала). Работает ТОЛЬКО в паре с z2p-ядром.
3. **Авто-обновление модулей**: хук `/etc/kernel/postinst.d/99-cmpunlocker-modules` + таймер (6ч) + скрипт `/usr/local/sbin/cmpunlocker-kernel-modules` — сами пересобирают NVIDIA-модули под новые ядра. Проверка: `cmpunlocker-kernel-modules --check`.
4. **Persistence**: без него CUDA мертва (cuCtxCreate=OOM) — сервис nvidia-persistenced держит карты.

## Обновление Proxmox: с 2026-11-30 — автоматически

Хост обновляет `host-update` (движок, таймеры и apt-хук — [update/](update/README.md)):
кнопка **Upgrade** в веб-интерфейсе и любой `apt` теперь безопасны — хук сам прячет новое
стоковое ядро из GRUB, собирает его `-z2p`-двойник и модули, гоняет гейт и готовит ребут;
ночью (04:15–08:00, на свободном хосте) хост перезагружается на новое ядро, после загрузки оно
проверяется, при неудаче — автоматический откат на прежнее.

- Состояние: строка `host-update:` в приветствии шелла ноды, `host-update status`,
  `journalctl -u host-update.service`, логи в `/var/lib/host-update/runs/`.
- Движок останавливается в безопасном состоянии (грузится прежнее ядро) и пишет письмо, если
  патчи не ложатся на новый исходник, модули не собираются или apt хочет что-то удалить.
  Вот это — повод позвать агента. **Письма с хоста пока не доходят** (mail.ru отклоняет
  прямую отправку: `550 non-local sender verification failed`) — нужен SMTP-релей в
  Datacenter → Notifications, см. [update/README.md](update/README.md).
- Первое настоящее обновление ядра автоматикой ещё не происходило; на ночь 2026-12-01
  поставлена репетиция реальной сборки (`--build-only`, ничего не устанавливает).

Ручной порядок ниже — на случай, если автоматика отключена или сломана.

## ⚠️ Ручной порядок (29-z2p → 31-z2p, pve 9.2.28 → 9.3.1; проверен 2026-11-29)

Скрипты — в [update/](update/README.md), рабочий каталог обновления `$WORK` (в тот раз `/root/upgrade-20261129`). Обозначения: `<старый>` — рабочее
z2p-ядро, `<новый>` — релиз из репозитория (например `7.0.14-31`).

```bash
# 0. До всего: baseline и сохранённое состояние в $WORK (nvidia-smi -q, journalctl -b -k, dpkg -l,
#    /boot/grub/grub.cfg, /etc/default/grub, pct config 101, репо-копии cmpunlocker-a100-ss.conf и gen3-boot)
apt-get update && apt list --upgradable && apt-get -s dist-upgrade          # должно быть 0 к удалению
apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade
# сток-ядро <новый>-pve встало первым в GRUB — а это лотерея BAR1. Сразу убрать его из /boot (ловушка 10):
mkdir -p /boot/.trial-hidden && mv /boot/vmlinuz-<новый>-pve /boot/.trial-hidden/ && update-grub
apt-get install -y --no-install-recommends proxmox-headers-<новый>-pve      # до z2p-headers (ловушка 6)
cmpunlocker-kernel-modules --kernel <новый>-pve                             # модули под сток (запас)

cd /root/kernel-p2p/pve-kernel
cp -p proxmox-kernel-<старый>-z2p-pve_*.deb proxmox-headers-<старый>-z2p-pve_*.deb $WORK/   # make clean их сотрёт
git checkout -- Makefile && git fetch origin && git checkout -q origin/master
sed -i 's/^KREL_EXTRA=.*/KREL_EXTRA=-z2p/' Makefile
# сабмодуля: `git submodule update` новый коммит не притянет (ловушка 9)
git -C submodules/ubuntu-kernel fetch --depth 1 origin tag Proxmox-7.0-<дата>      # тег — из git ls-remote
git -C submodules/ubuntu-kernel checkout --detach $(git ls-tree origin/master submodules/ubuntu-kernel | awk '{print $3}')
git submodule update --init --depth 1 submodules/zfsonlinux
(cd submodules/ubuntu-kernel && for p in ../../patches/kernel/990*.patch; do patch --dry-run --batch -p1 <"$p"; done)  # без FAILED
make build-dir-fresh 2>&1 | tee $WORK/build-dir-fresh.log
grep -E "FAILED|fuzz|\.rej" $WORK/build-dir-fresh.log                           # пусто
grep -c "CMP 170HX" proxmox-kernel-7.0.14/ubuntu-kernel/drivers/pci/quirks.c    # 5
mk-build-deps -ir -t "apt-get -y -o Debug::NoLocking=1" proxmox-kernel-7.0.*/debian/control
nohup nice -n 15 make deb > $WORK/build.log 2>&1 &         # 30–50 минут; пакеты готовы с появлением *.changes
dpkg -i proxmox-kernel-<новый>-z2p-pve_*.deb               # хук модулей запустится, но без headers не соберёт
dpkg --purge proxmox-headers-<новый>-z2p-pve 2>/dev/null; dpkg --force-conflicts -i proxmox-headers-<новый>-z2p-pve_*.deb
cmpunlocker-kernel-modules --kernel <новый>-z2p-pve && cmpunlocker-kernel-modules --check
apt-get remove -y proxmox-kernel-7.0-build-deps && apt-get check           # иначе apt предложит снести z2p-headers
mv /boot/.trial-hidden/vmlinuz-<новый>-pve /boot/ && update-grub            # сток обратно (2-я запись), z2p — первая
# страховка первой загрузки (ловушка 11) и гейт
install -m 0755 update/kernel-trial-guard /usr/local/sbin/ && install -m 0644 update/kernel-trial-guard.{service,timer} /etc/systemd/system/
echo -e "NEW_KERNEL=<новый>-z2p-pve\nOLD_KERNEL=<старый>-z2p-pve\nSTOCK_KERNEL=<новый>-pve\nMARK=$WORK/kernel-confirmed" > /etc/kernel-trial-guard.env
systemctl daemon-reload && systemctl enable kernel-trial-guard.timer       # только enable: стартует на следующей загрузке
WORK=$WORK update/prereboot-gate.sh <новый>-z2p-pve <старый>-z2p-pve        # GATE: ALL PASS
reboot
# хост ответил по SSH на новом ядре:
WORK=$WORK update/postboot-confirm.sh <новый>-z2p-pve                       # файл-подтверждение + отчёт
nvidia-smi -i 0000:09:00.0 -pl 250                                           # лимит A100 не переживает ребут
systemctl disable --now kernel-trial-guard.timer
```

Быстрая проверка перед сборкой: `grep ^KVER= /root/cmpunlocker-0.5/driver/build.sh` — должно быть `KVER="$(uname -r)"` (без хардкодов!).

### Ловушки, подтверждённые при обновлениях 2026-11-06 (28-z2p), 2026-11-16 (29-z2p) и 2026-11-29 (31-z2p)

1. **Грязный Makefile**: после прошлой сборки `KREL_EXTRA=-z2p` висит в Makefile → `git checkout -- Makefile` ПЕРЕД `git checkout origin/master`, иначе checkout откажется.
2. **mk-build-deps**: путь к control — `proxmox-kernel-7.0.14/debian/control` (каталог БЕЗ патчлевела версии; `proxmox-kernel-7.0.14.29/` не существует). Работает glob `proxmox-kernel-7.0.*/debian/control`.
3. **lintian хвостит**: после записи нужных deb (kernel+headers готовы!) lintian проверяет 126-мегабайтный пакет ~20 мин (процесс R, не вис) — можно не ждать, пакеты уже на диске. Признак готовности — `proxmox-kernel-7.0_<версия>_amd64.changes`.
4. **Хук модулей НЕ срабатывает при `dpkg -i` ядра z2p** (headers ставятся позже с --force-conflicts) → модули MISSING. Перед ребутом ОБЯЗАТЕЛЬНО: `cmpunlocker-kernel-modules --kernel <новое-z2p-имя>` (~70 c, «ready for the next boot») и проверить `find /lib/modules/<имя>/updates -name nvidia.ko`.
5. **⚠️ apt-get check = "Unmet dependencies" ПОСЛЕ установки z2p-headers с --force-conflicts** — это конфликт метапакета `proxmox-kernel-7.0-build-deps` с z2p-headers (mk-build-deps добавляет ему Conflicts на пакеты, которые собирает этот источник). **НИКОГДА не запускать слепо `apt --fix-broken install`** — он предложит REMOVE proxmox-headers-…-z2p (поломает будущие пересборки модулей). Лечение: `apt-get remove proxmox-kernel-7.0-build-deps` (метапакет, mk-build-deps пересоздаст при следующей сборке) → `apt-get check` чистый.
6. **Сток-headers нового релиза конфликтуют с z2p-headers того же релиза** → стоковые ставить *до* z2p-headers (так было 11-16 и 11-29), тогда и под сток-ядро есть модули. Порядок обратный — и сток-ядро останется без NVIDIA-модулей. **НЕ сносить прошлый z2p-пакет** — он рабочий fallback в GRUB Advanced (с модулями; с 2026-11-30 это `29-z2p`).
7. **install.sh после загрузки НЕ нужен**, если модули собрал cmpunlocker-kernel-modules под новое ядро (юзерспейс не менялся). Он нужен только при смене версии драйвера — и тогда проверить cmp-pcie-gen2.conf (перезаписывает).
8. **`cmpunlocker-kernel-modules --install-headers` не находил пакет headers** («no headers package found for …») — 11-16 и 11-29 оба раза ставили руками. Причина: `apt-cache policy | grep -q` под `pipefail` — grep выходит первым, apt-cache умирает от SIGPIPE (rc 141). Исправлено 2026-11-29 в `cmpunlocker-kernel-modules` из этого репо (сначала capture, потом `case`); на хосте та же версия.
9. **Сабмодуля ядра не подтягивается штатно**: у `git.proxmox.com/git/mirror_ubuntu-kernels` нет HEAD (ветки `jammy/master`, `lunar/master`, теги `Proxmox-7.0-<дата>`), поэтому `git fetch origin` в pve-kernel кончается «couldn't find remote ref HEAD» (безвредно), а `git submodule update` новый коммит не приносит. Фетчить по тегу (см. выше). 9902 на новом исходнике ложится со сдвигом (контекст уезжает из-за серии патчей Proxmox) — это нормально, контролируется `patch --dry-run`.
10. **Между dist-upgrade и установкой z2p первым в GRUB стоит сток-ядро** (у него выше релиз). В этом окне (~40 минут сборки) случайный ребут грузит лотерейное ядро. Прятать его надо переносом `vmlinuz` из `/boot` (в `/boot/.trial-hidden/`): `10_linux` включает в меню **любой** `/boot/vmlinuz-*`, переименование его не убирает (проверено 11-29).
11. **Консоли у хоста нет** (видеокарты нет, GRUB без serial), а своё окружение GRUB на LVM не пишет (по проверке самого `00_header`), так что «грузить новое ядро один раз» через `grub-reboot` здесь не вариант. Поэтому guard: через 20 минут после загрузки пробного ядра без файла-подтверждения он возвращает предыдущее z2p ([update/](update/README.md)). Не покрывает зависание до systemd — тогда нужен физический доступ и видеокарта.
12. **Каталог сборки называется по версии исходника, не по релизу**: pve-kernel `7.0.14-31` собирается в `proxmox-kernel-7.0.14/`, а не `proxmox-kernel-7.0.14-31/`. Автоматика 2026-12-01 споткнулась именно об это (`cut -d. -f1-3` оставлял `-31`) — с тех пор путь проверяется офлайн-тестом на фейковом дереве.
13. **`mk-build-deps -i` отказывает при пересборке того же релиза**: его метапакет конфликтует с бинарными пакетами исходника, то есть с уже установленными `-z2p` ядром и headers этого релиза (`dpkg --unpack failed`). Для нового релиза это не мешает (его z2p-пакетов ещё нет), для повтора — мешает. Автоматика поэтому ставит зависимости напрямую: `apt-get satisfy "$(Build-Depends из proxmox-kernel-<версия>/debian/control)"`.
14. **Первый старт vLLM при загрузке хоста обрывается** (`gen3-boot` перезапускает CT101) — в логе контейнера остаётся `Traceback` от прерванного `vllm serve`. Это не ошибка: второй старт чистый. Счётчик `tb` в tripwire.log после ребута хоста показывает +1 именно из-за него.

**Ядер в меню с 2026-11-30 три** (по просьбе «удали старые, оставь рабочее и для отката»): рабочее `7.0.14-31-z2p-pve`,
откатное `7.0.14-29-z2p-pve` (GRUB Advanced, модули на месте), сток `7.0.14-31-pve` (обязателен: мета-пакет
`proxmox-kernel-7.0` зависит от стока текущего релиза, через него приходят новые). Удалены: `26-z2p`, `28-z2p` (их
модули без `cmp_a100_ss`), сток `7.0.2-6`, `28`, `29`, headers к ним и остатки модулей в `/usr/lib/modules`
(+7 ГБ). Лог: `/root/upgrade-20261129/kernel-cleanup-20261130.log`. Новые релизы будут накапливаться снова
(≈1.2 ГБ на ядро) — автоматической чистки нет.

Хронология обновлений: 11-06 → pve 9.2.26 + 28-z2p; 11-16 → pve 9.2.28 + 29-z2p (даунтайм vLLM ~4 мин); 11-29 → pve 9.3.1 + 31-z2p (даунтайм vLLM 5 мин 54 с; ключевые строки драйвера за загрузку совпадают с 29-z2p один в один, SS0/SS1/LMR на всех трёх картах те же, matmul 209–216 TFLOPS = до).

## Известные ловушки

- **Зависшая карта** (после неудачного GSP-старта: `GPU failed probe-time init` / BAR1 0M) не поднимается ни rmmod-циклами, ни unbind/rescan. Лечит только обесточивание: кнопка питания НЕ помогает (дежурные 5VSB живы) — выдернуть из розетки на ~15 сек.
- **nvidia-smi на мёртвых картах виснет** и ломает shutdown — не запускать, диагностика по dmesg.
- **install.sh перезаписывает** /etc/modprobe.d/cmp-pcie-gen2.conf — после каждого install проверять содержимое (должна быть строка `RmForceEnableGen2=1;RMPcieLinkSpeed=0x1`).
- Прерванный `dpkg -i` headers оставляет пакет «in a mess» и симлинк build.dpkg-new → `dpkg --purge` + повторная установка + `dpkg --configure -a`.
- Python-heredoc на хосте — только с кавычками `<<'PYEOF'`, иначе `\n` в C-строках превращается в перевод строки.
- SSH-BatchMode скрипты: `pkill -f <строка>` убивает собственную ssh-сессию, если строка есть в команде.
- GRUB: править `GRUB_CMDLINE_LINUX_DEFAULT` только заменой всей строки (порядок слов меняется). Сейчас там: `quiet pci=realloc intel_iommu=on iommu=pt` (realloc нужен для раскладки BAR).

## P2P между картами — статус: НЕ РАБОТАЕТ на этом железе

Проверены все пути (2026-10-22..23, 5 комбинаций — все вешали холодную загрузку): драйверы 615.71.09/610.57.04/610.43.02 + патчи bayley BAR1-P2P (0011/0013/0015) + regkey ForceP2P/без + IOMMU on/off. Mailbox-путь (ветка amogh P2P + trap31 PLM 0x0012277c) открывает флаги canAccessPeer=YES, но убивает CUDA-контексты — партия карт не принимает (подтверждено автором репо в коммите 14b38f7). Работает у других на серверных платах (gist ropuls, satspace-cpu/cmp170hx-linux-p2p, bayley issue #1) — на X99+PLX+3 карты нет.

Заделы на диске: p2p-ядро 7.0.14-25-p2p-pve (GRUB Advanced), ветка /root/cmpunlocker-p2p, .run'ы 610.43.02/610.57.04/615.71.09 в /root, тесты /root/p2p_probe.py и /root/p2p_check.py, патчи в driver/patches/p2p-parked/. Возобновлять только после апдейтов авторов (Discord cmpunlocker) + serial console лог зависания.

## Ключевые каталоги

- `/root/cmpunlocker-0.5/` — рабочее дерево cmpunlocker (запускать `./install.sh`; патчи в driver/patches/)
- `/root/kernel-p2p/pve-kernel/` — исходники ядра Proxmox + наши патчи + собранные deb
- `/root/NVIDIA-Linux-x86_64-615.71.09.run` (+ 610.57.04, 610.43.02) — юзерспейс-драйверы
- `/usr/local/sbin/cmpunlocker-kernel-modules` — хелпер синхронизации модулей с ядрами
- BIOS: **Above 4G Decoding = Enabled** (без него 3 карты не поднимаются вообще!)

---

## 2026-11-27: после фьюз-прожига (80GB/SM/Gen3-фьюзы) — текущее состояние

Картины (с 2026-11-28 12:38 — как до перестановки, см. последний раздел): CMP 170HX на 05:00.0 и 06:00.0 (0x20c2) + ec61, перестращенная ПОЛНОСТЬЮ под A100 PCIe 80GB, на 09:00.0 (0x20b5, LnkCap Gen4). GT 520 вынута.

**Работает:** 3× 81920 MiB (nvidia-smi); Gen3 x16 на 05 и 06, Gen3 **x8** на 09 (A100-карта; ретрейн gen3.service после инициализации драйвера); vLLM CT101 на 3 картах; SM 112/106/106 (прожиг открыл SM!).

**Загрузка теперь:** ядро z2p то же имя (пересобрано) → драйвер = /root/cmpunlocker-0.5 (80gb-профиль по умолчанию в build.sh + constants.yaml, Gen3-значения в pcie-gen2.patch, путь SS для 0x20B5 за параметром cmp_a100_ss, включён в modprobe.d — см. раздел ниже). gen3.service (был gen2.service; с 2026-11-27 17:14 — версия по device id, адреса слотов не важны): (1) REBAR A100-карты 128G→32G setpci 0xbc0 + remove/rescan, (2) если карта осталась без драйвера — перечислить плату PLX под ней (окна мостов → off, корневой порт remove, rescan), (3) Gen3-ретрейн CMP-карт (/root/gen3_retrain.py), (4) reboot CT101 (перемонтирует /dev/nvidia* после rescan). Откат: revert патчей → builder --force → reboot; старая адресная версия скрипта — `/root/backup-idbased-20261127/`.

**Известные хвосты:**
1. ~~GPU2 (A100-зашитая) считает на ~9 TFLOPS вместо ~214~~ — **РЕШЕНО** в ночь на 2026-11-27: `cmp_a100_ss=1`, теперь ~214 TFLOPS. См. следующий раздел.
2. ~~CUDA видит 63GiB на CMP-паре~~ — **РЕШЕНО** 2026-11-27: `cmp_lmr=0x28b`, теперь 79 ГиБ на всех трёх. См. раздел ниже.
3. A100-карта x8 (не x16; в слоте 06 давала x4): **дефект карты** — AC-конденсаторы лейнов на edge-разъёме. Проверено перестановкой 2026-11-27/28: в проверенном x16-слоте 06 она даёт x4, CMP в её старом слоте 09 — x16, обратно в 09 — снова x8.
4. P2P матрица GNS (NCCL и раньше ходил через SHM — не регрессия).
5. persistence на A100-карте не ставится (Unknown Error, artifact rescan-пути).

## 2026-11-27 (ночь): A100-карта — полная SM-производительность РАБОТАЕТ

**Результат:** A100-зашитая карта (09:00.0, 0x20b5) даёт ~214 TFLOPS на 8192² fp16 matmul
(было 9.2), на уровне CMP-пары. Замер после холодной загрузки в рабочей конфигурации:
212.1 / 213.7 / 214.0 TFLOPS (05 / 06 / 09).

**Что было на самом деле** (хост не «крашился» — карта просто не проходила probe,
ядро доживало до конца загрузки):
- minimal-попытка, Booter **0x5**: restore регистров WPR2 (0x1fa824/28) — обычная запись,
  а они закрыты PLM WPR_CFG (0x1fa7cc) / WPR (0x1fa7c4). В minimal-пути открывался только
  FEAT → запись молча отбрасывалась, WPR2 оставался «поднятым», настоящий booter выходил
  за 5 мс с 0x5. Рабочее состояние WPR2 — `HI == 0` (down); `kgspIsWpr2Up_TU102` смотрит
  именно на HI.
- полный CMP-цикл, **falcon halt timeout (0x65)**: зависал на первом же PCIe-запуске
  booter'а после записи CFG1/LMR + SM-RECONFIG. У A100 стоковое `LMR=0x28b`, а цикл пишет
  `0x20b` (профиль CMP) — вероятный виновник. Сама запись SS0/SS1 безвредна (проверено
  отдельно). CFG1/LMR/SM-RECONFIG на этой карте не трогать.

**Как устроено.** Module parameter `cmp_a100_ss` (kernel-open/nvidia/nv-pci.c, патч
`a100-ss-param.patch`, читается из kernel_gsp.c):
- `0` — карта грузится стоком, SM задушен (~9 TFLOPS). Default, если нет записи в
  modprobe.d: загрузка не может «зависнуть» из-за этого пути.
- `1` — рабочий режим: открыть WPR_CFG → WPR → FEAT через SEC2 post-bootloader payload
  (по одному запуску booter'а на PLM, restore WPR2 перед каждым), restore WPR2, записать
  `SS0=0x88888888` / `SS1=0x8` (0x82381c / 0x823820), rebuild stock signature, populate
  WPR meta, обычная загрузка GSP. CMP-шные CFG1/LMR, SM-RECONFIG и PCIe-секция
  пропускаются.
- `2` — контрольный прогон: то же самое без записи SS0/SS1.
- Включено: `/etc/modprobe.d/cmpunlocker-a100-ss.conf` (`options nvidia cmp_a100_ss=1`).
  Откат — удалить файл, reboot.

**Файлы:**
- `/root/a100-work/mkpatches.py` — перегенерирует `sec2-postbl-plm-ss-cfg.patch`,
  `booter-verify.patch`, `a100-ss-param.patch` из pristine-тарбола (правки с exact-match
  якорями, `diff -Naur`, в конце прогон всего PATCH_ORDER на свежем дереве). Хунки руками
  не править.
- `/root/a100-work/deploy.py` — бэкап + deploy + read-constants; `--revert` возвращает
  pre-A100 набор.
- Бэкапы: `/root/cmpunlocker-0.5-backups/pre-a100-20261127` (патчи, build.sh,
  constants.yaml), `modules-pre-a100-20261127`.
- `/root/a100-work/a100-ss-test.sh <0|1|2> [reset]` — эксперимент без ребута:
  перегружает модули, снимает лог, лог `/var/log/a100-ss-test.log`. CT101 должен быть
  остановлен. `reset` возвращает WPR2/SS0/SS1 (срабатывает только пока PLM открыты).
- `/root/a100-work/gpu_regs.py [BDF]` — WPR2 / PLM / SS0 / SS1 через BAR0 у всех трёх карт.

**Проверка после загрузки:**
```
cat /sys/module/nvidia/parameters/cmp_a100_ss            # 1
journalctl -b -k | grep -E "GPU2.*(A100|BooterLoad)"
#  A100 WPR2 restore want=0x1ffffe00/0x00000000 read=0x1ffffe00/0x00000000
#  A100 SS unlock SS0 0x00000000->0x88888888 SS1 0x00000000->0x00000008
#  normal BooterLoad status=0x0
```
Стоковое SS0 у этой карты — `0x00000000` (а не 0x02042073, как читалось раньше). Если у A100
в логе `Booter failed ... 0x5` — WPR2 остался «поднятым»: убрать опцию, reboot (reset
ставит HI=0).

**Замер:** `/root/gpubench.py` →
`pct exec 101 -- docker run --rm --runtime=nvidia --entrypoint python3 -v /root/gpubench.py:/gpubench.py:ro vllm-sm80:q38fn /gpubench.py`
(контейнер qwen-intel на время замера остановить).

**Без изменений:** A100 x8, P2P GNS (63 GiB на CMP-паре решены — см. следующий раздел).

**Загрузка проверена целиком (2026-11-27 01:30):** reboot → gen3.service (REBAR-фикс A100, ожидание
всех 3 карт, Gen3-ретрейн, рестарт CT 101) → vLLM готов без рук за 5.7 минуты (01:30:31 →
01:36:16), запрос проходит. CT 101 снова `onboot: 1` (отключали только на время замеров).

Всё, что относится к драйверу и загрузке, лежит в репозитории
https://github.com/givisok/cmp-170hx-driver-fuse (дерево cmpunlocker + отличия от upstream,
патчи ядра 9901/9902, host/, a100/, docs/). Файл 9902 на хосте поправлен: хук для 0x20b5 был
дописан без префикса `+` и молча отбрасывался (на работу не влияло — для этой карты quirk всё
равно выходит сразу, BIOS не назначает ей BAR0).

## 2026-11-27 (ночь, продолжение): CMP-пара — 79 ГиБ доступной памяти

**Результат:** CUDA/torch видит **79.3 ГиБ** на каждой из трёх карт (на CMP-паре было 63.4).
Тест памяти паттернами (`/root/a100-work/memtest.py`, 74 ГиБ на карту) — PASS на всех трёх.

**Причина.** Драйвер на GA100 берёт размер памяти из регистра `NV_PFB_PRI_MMU_LOCAL_MEMORY_RANGE`
(0x00100ce0, в патчах называется «LMR»): `LOWER_MAG` биты [9:4], `LOWER_SCALE` биты [3:0],
`fbSize = mag << (scale + 20)`. Профиль 8gb пишет `0x20b` = 32 × 2 ГиБ = 64 ГиБ — это для
непрожжённой карты (8 FBP × 8 ГиБ). После прожига у карт 10 FBP, но в регистр всё равно
писали 64. Профиль «80gb» менял только цифру для `nvidia-smi`. Правка late-pma тут ничего
не делает (только печатает «left reserved (backs WPR2)»).

**Фикс:** параметр модуля `cmp_lmr` (default `-1` = как раньше). `0x28b` = mag 40 = 80 ГиБ,
родное значение A100 80GB. Включено в `/etc/modprobe.d/cmpunlocker-a100-ss.conf`:

    options nvidia cmp_a100_ss=1 cmp_lmr=0x28b

Стоковые значения на холодной загрузке (mining-конфиг): `CFG1=0x02449000 LMR=0x288` (10 ГиБ),
патч пишет `CFG1=0x02779000 LMR=0x28b`. Откат: убрать `cmp_lmr` из строки options, reboot.

**Проверка в логе загрузки:** `journalctl -b -k | grep -E "POST-WRITE|SEC2_DEBUG_HEAP|WPR meta updated"`
→ `LMR=0x0000028b`, `fbSize=0x1400000000 wprStart=0x13f7800000`, `publicBytes=0x13d30f0000`.

**Инструменты** (`/root/a100-work/`): `cmp-reload.sh [параметр=значение…]` — перезагрузка модулей
с любыми параметрами, сама останавливает и запускает обратно vLLM (флаг `--keep-stopped` — оставить
остановленным для тестов; помнить: после явного `docker stop` контейнер не поднимется и после ребута,
пока не сделать `pct exec 101 -- docker start qwen-intel`). `memtest.py` — тест памяти, запускать в
контейнере с CUDA. `gpu_regs.py` теперь показывает и LMR.

**Без изменений:** P2P GNS.

## 2026-11-27 вечер: перестановка карт (A100 ↔ CMP@06)

Цель была проверить, даст ли A100-карта x16 в другом слоте. Поменяли A100@09:00.0 и CMP@06:00.0
местами, GT 520 вынули. Подробности и логи — `docs/rig-and-history.md`,
`docs/boot-logs/boot-swap-a100-at-06-20261127.txt`.

* **Результат:** A100-карта в слоте 06 — **Gen3 x4** (LnkCap карты и порта x16; CMP там всегда была
  x16; Retrain Link и `gen3_retrain.py` не помогают). CMP в слоте 09 — x16. Слот не виноват, карта — да.
* **Слетела загрузка обеих карт платы PLX#1 (05 и 06):** ядро расширило 32-битное окно платы под
  второй BAR0 и положило его на `e0000000-e20fffff`, внутрь MMCONFIG; `NVRM: request_mem_region
  failed for 16M @ 0xe0000000`, probe `-1`; окно `04:10.0` отключилось как неиспользуемое.
  Симптом: после загрузки видна только CMP@09.
* **Починено в `gen3-boot`** (версия по device id, установлена 17:14, откат в
  `/root/backup-idbased-20261127/`): карты без драйвера → перечисление платы (окна мостов off,
  корневой порт remove, rescan) → ядро планирует окна заново на `f0000000-f20fffff`. Проверено
  ребутом 17:16:49 — всё поднялось само, vLLM готова в 17:22:03, пул KV прежний.
* Ранги vLLM при A100@06 были: rank0 → CMP@05 (112 SM), rank1 → A100@06 (x4), rank2 → CMP@09.
* **2026-11-28 12:38: карты вернули на места** (A100@09, CMP@05/06; GT 520 не возвращали). A100 снова
  **Gen3 x8** — с учётом x4 в слоте 06 это её потолок: работают лейны 0–7. Перечисление платы
  сработало и здесь: без GT 520 ядро само переносит 32-битное окно платы №2 с `fb500000` на
  `e0000000-e10fffff`, и A100 без этого шага мертва. Всё поднялось само, vLLM готова в 12:43:59.
  Ранги: rank0 → CMP@05 (112 SM), rank1 → CMP@06, rank2 → A100@09.
* Карты можно ставить в любые слоты: скрипт ищет их по device id, проверено в двух раскладках.
