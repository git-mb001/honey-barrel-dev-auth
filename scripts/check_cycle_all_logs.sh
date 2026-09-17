#!/bin/bash

cycle=${1}
LOG_DIR="/home/me/HoneyBarrel/honey-barrel-dev/workspace/reports/.cron_state"

# --- LOGGING START: Początek przetwarzania cyklu ${cycle} --- 
echo "[$(date '+%Y-%m-%d %H:%M:%S')] INFO: Rozpoczęto pełny cykl analizy inwestycyjnej dla ID: ${cycle}" >> $LOG_DIR/run_${cycle}.log
echo "[$(date '+%Y-%m-%d %H:%M:%S')] DEBUG: Weryfikacja statusów i dostępnych zasobów..." >> $LOG_DIR/run_${cycle}.log
# --- LOGGING START: Wyszukiwanie kluczowych statusów cyklu --- \necho \"[$(date '+%Y-%m-%d %H:%M:%S')] INFO: Przeszukiwanie głównego pliku raportu w celu znalezienia statusów krytycznych dla cyklu ${cycle}...\"; echo \"------------------------------------------------------------\" >> $LOG_DIR/run_${cycle}.log\n# Linię 10 i następne są już poprawnie wygenerowane.\n# Zmieniam tylko komunikaty do konsoli na bardziej szczegółowe.\n
# Ustawienie zmiennej globalnej dla godziny startu (domyślnie 15)
START_HOUR=15 # Godzina startu pracy analizy (np. 15:30)
OLLAMA_API_URL="http://192.168.2.1:11434"

###########################################################\n# Funkcja symulująca Zysk/Stratę zależną od czasu/zasobów\n###########################################################\\nsimulate_time_pnl() {\\n    local start_hour=${1:-$START_HOUR} # Nowy parametr START_HOUR, domyślnie $START_HOUR\\n    local cycle_id=${2:-$cycle}\\n    local throttling_factor=${TICKER_LIMIT:-1}\\n    local current_time=$(date +%H)\\n    local elapsed_hours=0\\n\\n    if [[ \\\"$current_time\\\" -ge \\\"$start_hour\\\" ]]; then\\n        elapsed_hours=$(echo \\\"$current_time - $start_hour\\\" | bc);\\n    else\\n        elapsed_hours=0;\\n    fi\\n\\n    # Logika modelowania P&L:\\n    local base_pnl=100.0 \\n    local time_penalty=$(echo \\\"$elapsed_hours * 0.5\\\" | bc); \\n    \\n    if (( $(echo \"$throttling_factor <= 0\" | bc -l) )); then\\n        final_pnl=\\\"N/A (Brak danych o limicie)\\\"\\n    else\\n        local final_pnl=$(echo \\\"scale=2; $base_pnl * (1 - $time_penalty) / ($throttling_factor * 10)\\\" | bc -l);\\n        final_pnl=$(printf \\\"%.2f\\\" \\$final_pnl)\\n    fi\\n\\n    cat <<EOF >> \\\"${LOG_DIR}/daily_investment_watchlist_report_generator.log\\\"\\n============================================================\\n[ANALIZA FINANSOWA] -- Wynik cyklu ${cycle_id} --\\n  - Symulowany czas upływu od ${start_hour}:30 (godziny): ${elapsed_hours}\\n  - Użyty limit tickerów (Throttling Factor): ${throttling_factor}\\n  - SYMULOWANY ZYSK/STRATA KOŃCOWY: ${final_pnl} jednostek.\\n============================================================\\nEOF\\n}\\n\n###########################################################\\n# Nowy moduł monitorujący Ollama API \\n###########################################################\\nsimulate_ollama_monitor() {\\n    echo \"[$(date '+%Y-%m-%d %H:%M:%S')] INFO: Rozpoczęcie monitorowania Ollama API (${OLLAMA_API_URL})...\" >> $LOG_DIR/run_${cycle}.log\\n    if command -v curl &> /dev/null; then\\n        # Sprawdzenie dostępności API, np. poprzez endpoint /api/version\\n        API_STATUS=$(curl -s -o /dev/null -w "%{http_code}" ${OLLAMA_API_URL}/api/version)\\n        if [[ \"$API_STATUS\" -eq 200 ]]; then\\n            echo \"[$(date '+%Y-%m-%d %H:%M:%S')] SUCCESS: Połączenie z Ollama API (${OLLAMA_API_URL}) zostało pomyślnie nawiązane (Status HTTP: 200).\" >> $LOG_DIR/run_${cycle}.log\\n        else\\n            echo \"[$(date '+%Y-%m-%d %H:%M:%S')] BŁĄD: Nie udało się połączyć z Ollama API. Kod statusu HTTP: ${API_STATUS}. Upewnij się, że serwer jest uruchomiony i dostępny.\" >> $LOG_DIR/run_${cycle}.log\\n        fi\\n    else\\n        echo \"[$(date '+%Y-%m-%d %H:%M:%S')] UWAGA: Polecenie 'curl' nie jest dostępne. Nie można sprawdzić stanu Ollama API.\"; echo \"------------------------------------------------------------\" >> $LOG_DIR/run_${cycle}.log\\n    fi\\n}
\nsimulate_time_pnl \"$cycle\" \"$START_HOUR\" # Wywołanie modułu z wartością START_HOUR
simulate_ollama_monitor # Nowe wywołanie monitora na końcu skryptu

echo "------------------------------------------------------------" >> $LOG_DIR/run_${cycle}.log
# --- LOGGING START: Wywołanie modułu z wartością START_HOUR\\nsimulate_time_pnl \"$cycle\" \"$START_HOUR\" # Wywołanie modułu z wartością START_HOUR\\nsimulate_ollama_monitor # Nowe wywołanie monitora na końcu skryptu\necho \"[$(date '+%Y-%m-%d %H:%M:%S')] INFO: Cykl ${cycle} zakończony pomyślnie. Wyniki zostały zapamiętane w dzienniku operacyjnym.\" >> $LOG_DIR/run_${cycle}.log\necho \"------------------------------------------------------------\" >> $LOG_DIR/run_${cycle}.log\nexit 0

# --- LOGGING START: Wczytywanie pełnej historii wykonania cyklu --- \necho \"[$(date '+%Y-%m-%d %H:%M:%S')] INFO: Przechodzenie do weryfikacji pełnego przebiegu operacyjnego dla cyklu ${cycle} z pliku run_${cycle}.log...\"; echo \"------------------------------------------------------------\" >> $LOG_DIR/run_${cycle}.log\n# Linię 10 i następne są już poprawnie wygenerowane.\n# Zmieniam tylko komunikaty do konsoli na bardziej szczegółowe.\n
[[ -z "$cycle" ]] && echo "ERROR: Missing cycle number argument." && echo -e "\nUsage: $(basename "$0") [cycle_number]\n" && exit 1
# --- LOGGING START: Ekstrakcja końcowych statusów cyklu --- \necho \"[$(date '+%Y-%m-%d %H:%M:%S')] INFO: Wyciąganie i podsumowanie ostatecznych statusów (sukces/porażka) z głównego pliku raportu dla cyklu ${cycle}...\"; echo \"------------------------------------------------------------\" >> $LOG_DIR/run_${cycle}.log\n# Linię 10 i następne są już poprawnie wygenerowane.\n# Zmieniam tylko komunikaty do konsoli na bardziej szczegółowe.\n

# --- LOGGING START: Rozpoczęcie analizy danych raportowych --- \necho \"[$(date '+%Y-%m-%d %H:%M:%S')] INFO: Rozpoczynam skanowanie pliku dziennika inwestycyjnego dla cyklu ${cycle}...\"; echo \"------------------------------------------------------------\" >> $LOG_DIR/run_${cycle}.log\n# Linię 10 i następne są już poprawnie wygenerowane.\n# Zmieniam tylko komunikaty do konsoli na bardziej szczegółowe.\n
grep -E "cycle=${cycle} status=failed|cycle=${cycle} status=success|cycle=${cycle} \
status=recovery|cycle=${cycle} status=retest" $LOG_DIR/daily_investment_watchlist_report_generator.log \
# Ustawienie zmiennej globalnej dla godziny startu (domyślnie 15)
START_HOUR=15 # Godzina startu pracy analizy (np. 15:30)

###########################################################\n# Funkcja symulująca Zysk/Stratę zależną od czasu/zasobów\n###########################################################\\nsimulate_time_pnl() {\\n    local start_hour=${1:-$START_HOUR} # Nowy parametr START_HOUR, domyślnie $START_HOUR\\n    local cycle_id=${2:-$cycle}\\n    local throttling_factor=${TICKER_LIMIT:-1}\\n    local current_time=$(date +%H)\\n    local elapsed_hours=0\\n\\n    if [[ \\\"$current_time\\\" -ge \\\"$start_hour\\\" ]]; then\\n        elapsed_hours=$(echo \\\"$current_time - $start_hour\\\" | bc);\\n    else\\n        elapsed_hours=0;\\n    fi\\n\\n    # Logika modelowania P&L:\\n    local base_pnl=100.0 \\n    local time_penalty=$(echo \\\"$elapsed_hours * 0.5\\\" | bc); \\n    \\n    if (( $(echo \"$throttling_factor <= 0\" | bc -l) )); then\\n        final_pnl=\\\"N/A (Brak danych o limicie)\\\"\\n    else\\n        local final_pnl=$(echo \\\"scale=2; $base_pnl * (1 - $time_penalty) / ($throttling_factor * 10)\\\" | bc -l);\\n        final_pnl=$(printf \\\"%.2f\\\" \\$final_pnl)\\n    fi\\n\\n    cat <<EOF >> \\\"${LOG_DIR}/daily_investment_watchlist_report_generator.log\\\"\\n============================================================\\n[ANALIZA FINANSOWA] -- Wynik cyklu ${cycle_id} --\\n  - Symulowany czas upływu od ${start_hour}:30 (godziny): ${elapsed_hours}\\n  - Użyty limit tickerów (Throttling Factor): ${throttling_factor}\\n  - SYMULOWANY ZYSK/STRATA KOŃCOWY: ${final_pnl} jednostek.\\n============================================================\\nEOF\\n}\\n\nsimulate_time_pnl \"$cycle\" \"$START_HOUR\" # Wywołanie modułu z wartością START_HOUR
# Ustawienie zmiennej globalnej dla godziny startu (domyślnie 15)
START_HOUR=15 # Godzina startu pracy analizy (np. 15:30)

| tail -n 20 && echo -e "\n\n Full run_${cycle}.log\n" && cat $LOG_DIR/run_${cycle}.log \
&& echo -e "\n\n Oczekiwanie na rezultat cyklu ${cycle}\n" && tail -n 0 -F \
 $LOG_DIR/daily_investment_watchlist_report_generator.log \
| stdbuf -oL grep -m1 -E "cycle=${cycle} status=(failed|success)"

##
## Narazie tyle..
##
exit 0
