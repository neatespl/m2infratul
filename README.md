# m2infratul

Konfiguracja Ansible uruchamiana z **Semaphore UI** na `nansible01` (https://10.10.11.11, projekt `m2infratul`).
Semaphore pobiera to repo (gałąź `main`) przed każdym zadaniem — zmiany wprowadzamy tylko przez commit + push.

## Struktura
| Ścieżka | Co |
|---|---|
| `inventories/marcel2/hosts.yml` | serwery i grupy |
| `inventories/marcel2/group_vars/all/main.yml` | konta (`managed_users`, `removed_users`), pakiety bazowe, konto serwisowe |
| `inventories/marcel2/group_vars/all/vault.yml` | sekrety (ansible-vault), np. `vault_neates_password_hash` |
| `roles/users` | konto serwisowe `ansible` (klucz + sudo NOPASSWD), konta adminów, logowanie hasłem przez SSH, AllowUsers |
| `roles/baseline` | pakiety bazowe |
| `playbooks/` | `ping`, `bootstrap`, `users`, `baseline`, `update` |

## Typowe czynności
- **Nowy użytkownik na wszystkich serwerach:** dopisz do `managed_users`, push, uruchom szablon *Konta*.
- **Usunięcie użytkownika:** przenieś nazwę do `removed_users`, push, *Konta*.
- **Hasło (to samo wszędzie):** `mkpasswd -m sha-512` → `ansible-vault edit inventories/marcel2/group_vars/all/vault.yml` → `vault_<user>_password_hash`.
- **Nowy serwer:** dopisz do `hosts.yml`, uruchom *Bootstrap* z `{"target":"<host>","bootstrap_user":"admneates"}`.
- **Aktualizacje:** szablon *Aktualizacja*; restart tylko gdy `update_reboot_allowed: true`. Pi-hole po kolei.
- Zmienna `target` (extra vars) zawęża dowolny playbook do hosta/grupy.

## Odtworzenie po awarii
Hasło vault, klucze i `config.json` Semaphore: `C:\Users\neates\_kredki\nansible01-semaphore.txt`.
Nowa VM → Semaphore + PostgreSQL → `config.json` (ten sam `access_key_encryption`) → projekt, klucze, repo → gotowe.
