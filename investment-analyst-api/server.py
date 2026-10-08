from flask import Flask, jsonify
import subprocess
import json
import os
from collections import defaultdict
from datetime import datetime

app = Flask(__name__)

# Ścieżka do logów systemowych
SYSLOG_PATH = '/var/log/syslog'

def parse_cron_logs(syslog_path):
    """
    Parsuje /var/log/syslog, aby znaleźć wpisy związane z CRON-em dla różnych podmiotów (firm).
    Wykorzystuje logikę zbliżoną do dostarczonego skryptu shellowego.
    Zwrot: dict - struktura danych: { companyName: [ {timestamp: '...', message: '...'}, ... ] }
    """
    logs_by_company = defaultdict(list)
    
    try:
        # 1. Pobieranie wszystkich potencjalnych nazw firm (kompanie) z linii zawierających "CRON"
        print("Searching for unique company names...")
        
        # Używamy awk, aby wydobyć ostatnie pole ($NF), które jest prawdopodobnie nazwą firmy po słowie CRON.
        # Przy założeniu, że format to: [DATA] [USER] CRON [etc.]
        command = f"awk '/CRON/ {{ print $NF }}' {syslog_path}"
        result = subprocess.run(command, shell=True, capture_output=True, text=True, check=True)
        
        # Filtrujemy i uzyskujemy unikalne nazwy
        potential_companies = set(line.strip() for line in result.stdout.splitlines() if line.strip())
        
        if not potential_companies:
            return {"error": "Nie znaleziono żadnych wpisów CRON w logach."}

        # 2. Iteracja przez każdą unikalną firmę i zbieranie powiązanych logów
        for company in potential_companies:
            company_logs = []
            print(f"Processing logs for company: {company}")
            
            # Konstrukcja zapytania do awk dla danej firmy
            # Szukamy linii zawierających 'CRON' ORAZ nazwę firmy.
            search_pattern = f'CRON.*{company}' # Uproszczony wzorzec
            
            # Wykonanie polecenia i przechwycenie wyniku
            log_command = f"awk '/CRON/ {{ if (NF > 3 && NF[4] ~ \"CRON\" && $0 ~ \"{company}\") {{ print }} }}' {syslog_path}"
            
            try:
                subprocess.run(log_command, shell=True, capture_output=True, text=True, check=False)
            except subprocess.CalledProcessError as e:
                 print(f"Błąd podczas parsowania dla {company}: {e}")
                 continue
            
            raw_logs = subprocess.run(f"awk '/CRON/ {{ if (NF > 3 && NF[4] ~ \"CRON\" && $0 ~ \"{company}\") {{ print }} }}' {syslog_path}", shell=True, capture_output=True, text=True).stdout
            
            if not raw_logs:
                continue

            for line in raw_logs.strip().splitlines():
                # Próba ekstrakcji daty i wiadomości z linii loga
                # Zakładamy format systemowy syslog: Month Day HH:MM:SS ...
                try:
                    timestamp_str = line[:20].strip() # Przyjmujemy pierwsze 20 znaków jako czas
                    # Używamy datetime do normalizacji czasu - zakładając bieżący rok
                    dt_obj = datetime.strptime(timestamp_str, "%b %d %H:%M:%S")
                    full_timestamp = dt_obj.strftime("%Y-%m-%d %H:%M:%S")
                except ValueError:
                    full_timestamp = "Nieznany Czas"
                
                # Cała linia to wiadomość
                message = line.strip()
                
                company_logs.append({
                    "timestamp": full_timestamp,
                    "message": message
                })
            
            logs_by_company[company] = company_logs
    
    except subprocess.CalledProcessError as e:
        print(f"Błąd wykonania polecenia shell: {e}")
        return {"error": f"Błąd wykonania komendy shell: {e}"}
    except FileNotFoundError:
        return {"error": f"Plik logów '{syslog_path}' nie został znaleziony. Upewnij się, że masz uprawnienia do odczytu."}

    return dict(logs_by_company)


@app.route('/api/cronlogs', methods=['GET'])
def get_cron_logs():
    """Endpoint API zwracający przetworzone logi CRON-a."""
    if not os.path.exists(SYSLOG_PATH):
         return jsonify({"error": f"Plik logów {SYSLOG_PATH} nie istnieje."}), 404

    try:
        logs = parse_cron_logs(SYSLOG_PATH)
        return jsonify(logs), 200
    except Exception as e:
        return jsonify({"error": f"Wystąpił błąd serwera podczas przetwarzania logów: {str(e)}"}), 500

# --- Endpoint dla celów testowych (opcjonalnie) ---
@app.route('/')
def home():
    return "Honey Barrel API Backend running. Use /api/cronlogs for cron logs."

if __name__ == '__main__':
    # W środowisku Docker lub w systemie produkcyjnym należy używać Gunicorn/Waitress, a nie app.run()
    print("!!! UWAGA: Uruchomienie na localhost tylko do testów !!!")
    app.run(debug=True, host='0.0.0.0', port=5000)