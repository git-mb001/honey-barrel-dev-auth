Najważniejsze zmiany w v2.1
===========================
30 tickerów — walidowane przy każdym uruchomieniu.
Rotacja jest persistent/state-based, a nie zależna od zegara.
NVDA → TSLA → ... → FFAI → NVDA.
Ticker nie jest konsumowany, jeżeli zapis do kolejki się nie powiedzie.
Dodany rotation_pending — transakcja rotacji może zostać automatycznie odtworzona po crashu/reboocie.
flock chroni całą zmianę stanu przed równoległymi instancjami crona.
Maksymalnie 5 aktywnych jobów.
Retry nie przesuwa rotacji.
Ochrona przed duplikatami QUEUED/RUNNING/DONE/FAILED.
Bezpieczniejsza migracja QUEUE → RUNNING.
Jeśli proces padnie w krytycznym momencie, następne uruchomienie wykonuje recovery.
Obsługa SIGTERM/SIGINT przez trap.
RUN_TIMEOUT_SECONDS=1800.
MAX_RETRIES=3.
Bardzo rozbudowany nagłówek dokumentujący założenia i gwarancje.
Skrypt przechodzi bash -n.

                    v2.1

             ┌─────────────────┐
             │ cron */3 min    │
             └────────┬────────┘
                      ↓
             ┌─────────────────┐
             │ persistent      │
             │ rotation index  │
             └────────┬────────┘
                      ↓
             wybierz NEXT ticker
                      ↓
             ┌─────────────────┐
             │ enqueue SUCCESS?│
             └──────┬─────┬────┘
                    │ TAK │ NIE
                    ↓     ↓
              advance     NIE advance
               index       index
                    │
                    ↓
             FIFO queue
                    ↓
             max 5 RUNNING
                    ↓
             generator
                    ↓
             SUCCESS / RETRY

30 tickerów → kolejno → co 3 minuty → 90 minut na cykl → żaden ticker nie jest gubiony → max 5 jednocześnie → brak ponownego dodania już wykonanego tickera.


