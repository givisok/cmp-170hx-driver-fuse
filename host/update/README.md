# Обновление хоста (Proxmox + ядро `-z2p`) — набор скриптов

Процедура целиком и ловушки — в [../HOST-README.md](../HOST-README.md), раздел «При обновлении
Proxmox». Здесь только то, что лежит в этом каталоге. Все пути — как на хосте `pve`.
Рабочий каталог обновления: `$WORK` (по умолчанию `/root/upgrade-current`; 2026-11-29 это был
`/root/upgrade-20261129`).

| Файл | Куда | Что делает |
|---|---|---|
| `kernel-trial-guard` | `/usr/local/sbin/` | «Страховка» первой загрузки нового ядра: если через 20 минут после загрузки работает пробное ядро и нет файла-подтверждения — выносит пробное и стоковое ядро этого релиза из `/boot` в `/boot/.trial-hidden/` (ничего не удаляет), `update-grub` и ребут на предыдущий z2p. Лог `/var/log/kernel-trial-guard.log`. |
| `kernel-trial-guard.service` / `.timer` | `/etc/systemd/system/` | Таймер `OnBootSec=20min`. После успешной загрузки: `systemctl disable --now kernel-trial-guard.timer`. |
| `prereboot-gate.sh <новое> [старое>] | `$WORK` | Гейт перед ребутом: пакет и файлы в `/boot`, модули cmpunlocker под новое ядро (vermagic, параметры `cmp_a100_ss`/`cmp_lmr`, версия = юзерспейсу), все загруженные сейчас модули есть в новом ядре, initrd (микрокод, модули), diff конфига, GRUB (первая запись = новое ядро, старое в меню, `pci=realloc`), guard, чистый `apt-get check`, опции драйвера, CT `onboot=1`. Выход 1 при любом FAIL. |
| `postboot-confirm.sh <новое>` | запускается из `$WORK` | Первое, что делать, когда хост ответил по SSH на новом ядре: пишет файл-подтверждение (guard больше не сработает), сохраняет логи загрузки, печатает отчёт `postboot-check.sh`. |
| `postboot-check.sh` | `$WORK` | Отчёт «только чтение»: ядро, микрокод, модуль nvidia и его параметры, `cmpunlocker-kernel-modules --check`, `nvidia-smi`, регистры SS0/SS1/LMR через `gpu_regs.py`, ключевые строки ядра за эту загрузку, `gen3.log`, упавшие юниты, CT, GPU-панель, версия PVE. |
| `vllm-health.sh` | CT 101 (`pct push`), запускать `pct exec 101 -- bash /root/vllm-health.sh` | HTTP-код `/v1/models` (ключ читается из конфига и не печатается), состояние контейнера, autowarm/tripwire, резидентность PLE, пул KV из лога vLLM. |

Настройки guard — `/etc/kernel-trial-guard.env` (пример 2026-11-29):

```
NEW_KERNEL=7.0.14-31-z2p-pve
OLD_KERNEL=7.0.14-29-z2p-pve
STOCK_KERNEL=7.0.14-31-pve
MARK=/root/upgrade-20261129/kernel-confirmed
```

Вариант отката руками, если новое ядро загрузилось, но что-то не так (то же, что делает guard):

```bash
mv /boot/vmlinuz-<новое>-z2p-pve /boot/vmlinuz-<новое>-pve /boot/.trial-hidden/ && update-grub && reboot
# вернуть в меню: mv /boot/.trial-hidden/vmlinuz-* /boot/ && update-grub
```

`vmlinuz` надо именно **уносить из `/boot`**: `10_linux` включает в меню любой `/boot/vmlinuz-*`,
какой бы суффикс ни был, — переименование его из меню не убирает.

Чего guard не покрывает: ядро, зависшее до запуска systemd. Для этого случая предыдущий z2p
остаётся в меню GRUB, но выбирать его нечем без видеокарты — консоли у хоста нет.
