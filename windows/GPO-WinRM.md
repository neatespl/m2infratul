# GPO: WinRM dla Ansible (m2ransible01)

Cel: m2ransible01 (10.1.1.11) laczy sie z komputerami z OU `RADIOWA` / `WOLOSKA` oraz z M2RAPP01 i M2SRVAPP20
przez WinRM (HTTP 5985, NTLM, wiadomosci szyfrowane) na koncie `MARCEL2\svc-ansible`.

**Stan (2026-12-03):** GPO zalozone skryptem `windows/ad-ansible-setup.ps1` (na DC jako SYSTEM), polaczone z OU
RADIOWA/WOLOSKA w `!COMPUTERS` i `!SERVERS`, filtr zabezpieczen: wszyscy (`-Wszystkie`). Ponizej opis reczny.

Najpierw: Semaphore -> **AD: konto svc-ansible** (zaklada konto i grupe `M2-Ansible-Admins`).

## Nowe GPO `M2 - WinRM Ansible`

Zarzadzanie zasadami grupy -> nowe GPO, **Konfiguracja komputera**:

1. **Usluga WinRM uruchamiana automatycznie**
   Preferencje -> Ustawienia Panelu sterowania -> Uslugi -> Nowa -> Usluga:
   nazwa `WinRM`, uruchamianie **Automatyczny**, akcja **Uruchom usluge**.

2. **Nasluchiwanie WinRM tylko dla m2ransible01**
   Zasady -> Szablony administracyjne -> Skladniki systemu Windows -> Zdalne zarzadzanie systemem Windows (WinRM) -> Usluga WinRM:
   - *Zezwalaj na zdalne zarzadzanie serwerem za posrednictwem WinRM*: **Wlaczone**, filtr IPv4: `*`, IPv6: puste
     (WinRM slucha na wszystkich adresach; kto moze sie polaczyc, ogranicza zapora w pkt 3)
   - *Zezwalaj na nieszyfrowany ruch*: **Wylaczone**
   - *Zezwalaj na uwierzytelnianie podstawowe (Basic)*: **Wylaczone**

3. **Zapora: 5985 tylko z 10.1.1.11**
   Zasady -> Ustawienia systemu Windows -> Ustawienia zabezpieczen -> Zapora Windows Defender z zabezpieczeniami
   zaawansowanymi -> Reguly przychodzace -> Nowa regula: Port, TCP **5985**, Zezwalaj, profile **Domena** (i Prywatny),
   nazwa `WinRM Ansible`, potem Wlasciwosci -> Zakres -> Zdalne adresy IP: **10.1.1.11**.

4. **svc-ansible jako lokalny administrator**
   Preferencje -> Ustawienia Panelu sterowania -> Uzytkownicy i grupy lokalne -> Nowa -> Grupa lokalna:
   akcja **Aktualizuj**, grupa **Administratorzy (wbudowana)**, Dodaj czlonka: `MARCEL2\M2-Ansible-Admins`.
   (NIE zaznaczac "Usun wszystkich czlonkow" - zostaja obecni administratorzy.)

5. **Polaczenie GPO**: OU `RADIOWA` i `WOLOSKA` (w `OU=!COMPUTERS`) oraz OU z serwerami M2RAPP01 / M2SRVAPP20.
   Na poczatek mozna podpiac tylko pod OU/grupe z M2RAPP01 i jednym komputerem testowym (filtr zabezpieczen).

## Sprawdzenie

- na komputerze: `gpupdate /force`, potem `winrm enumerate winrm/config/listener` (Transport HTTP, Port 5985)
  i `net localgroup Administratorzy` (jest `MARCEL2\M2-Ansible-Admins`)
- Semaphore -> **Komputery Windows: lista z AD**: kolumna WINRM = `tak`
- Semaphore -> **KlinikaXP: aktualizacja** z `komputery` = nazwa komputera testowego
