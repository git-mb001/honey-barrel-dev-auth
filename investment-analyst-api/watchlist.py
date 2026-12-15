"""Watch list management with multi-user support and personalization.

Backward compatible: the legacy ``watchlist`` table is preserved for existing
data and for callers that instantiate ``WatchListManager()`` without a
``user_id``.  New code should pass ``user_id`` to use per-user watchlists
and preferences.
"""
import json
import os
import sqlite3
from datetime import datetime
from pathlib import Path
from typing import List, Optional

from config import WATCHLIST_DB


class WatchListManager:
    """Manage user watch lists.

    Parameters
    ----------
    user_id : int | None
        If set, all operations are scoped to this user (new schema).
        If None, the legacy global ``watchlist`` table is used (backward compat).
    """

    def __init__(self, user_id: Optional[int] = None):
        self.db_path = WATCHLIST_DB
        self.user_id = user_id
        self._init_db()

    # ------------------------------------------------------------------ #
    # Schema
    # ------------------------------------------------------------------ #
    def _init_db(self) -> None:
        """Initialize database schema (legacy + new multi-user tables)."""
        with sqlite3.connect(self.db_path) as conn:
            # --- Legacy table (kept for backward compatibility) ---------
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS watchlist (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    ticker TEXT UNIQUE NOT NULL,
                    name TEXT,
                    added_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                    notes TEXT
                )
                """
            )

            # --- Users ---------------------------------------------------
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS users (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    username TEXT UNIQUE NOT NULL,
                    email TEXT UNIQUE NOT NULL,
                    password_hash TEXT NOT NULL,
                    role TEXT DEFAULT 'user',
                    is_active INTEGER DEFAULT 1,
                    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                )
                """
            )

            # --- Named watchlists per user ------------------------------
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS user_watchlists (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    user_id INTEGER NOT NULL,
                    name TEXT NOT NULL DEFAULT 'Default',
                    is_default INTEGER DEFAULT 0,
                    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
                    UNIQUE (user_id, name)
                )
                """
            )

            # --- Watchlist items ----------------------------------------
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS watchlist_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    watchlist_id INTEGER NOT NULL,
                    ticker TEXT NOT NULL,
                    name TEXT,
                    notes TEXT,
                    added_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                    FOREIGN KEY (watchlist_id) REFERENCES user_watchlists(id) ON DELETE CASCADE,
                    UNIQUE (watchlist_id, ticker)
                )
                """
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_watchlist_items_ticker "
                "ON watchlist_items(ticker)"
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_watchlist_items_wl "
                "ON watchlist_items(watchlist_id)"
            )

            # --- User preferences ----------------------------------------
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS user_preferences (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    user_id INTEGER NOT NULL UNIQUE,
                    theme TEXT DEFAULT 'dark',
                    default_algorithm TEXT DEFAULT 'xgboost',
                    default_horizon TEXT DEFAULT '30',
                    email_alerts INTEGER DEFAULT 0,
                    telegram_alerts INTEGER DEFAULT 0,
                    auto_refresh_seconds INTEGER DEFAULT 300,
                    language TEXT DEFAULT 'pl',
                    alpaca_api_key_id TEXT,
                    alpaca_api_secret_key TEXT,
                    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                    updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
                )
                """
            )

            # --- Migracja istniejących baz: dodaj kolumny Alpaca jeśli brakuje
            for col in ("alpaca_api_key_id", "alpaca_api_secret_key"):
                try:
                    conn.execute(
                        f"ALTER TABLE user_preferences ADD COLUMN {col} TEXT"
                    )
                except sqlite3.OperationalError:
                    # Kolumna już istnieje — pomiń
                    pass

            # --- Migrate legacy data into user 1 if no users exist ------
            self._migrate_legacy_data(conn)

            conn.commit()

    def _migrate_legacy_data(self, conn) -> None:
        """Move existing legacy watchlist rows into a default user (id=1).

        Runs only when the users table is empty, so it executes exactly once.
        """
        try:
            cur = conn.execute("SELECT COUNT(*) FROM users")
            if cur.fetchone()[0] > 0:
                return  # users already seeded

            cur = conn.execute("SELECT COUNT(*) FROM watchlist")
            legacy_count = cur.fetchone()[0]
            if legacy_count == 0:
                return  # nothing to migrate

            # Create a legacy/default user
            conn.execute(
                "INSERT INTO users (username, email, password_hash, role) "
                "VALUES (?, ?, ?, ?)",
                ("legacy", "legacy@local", "", "admin"),
            )
            legacy_user_id = cur.lastrowid if hasattr(cur, "lastrowid") else None
            if legacy_user_id is None:
                cur2 = conn.execute("SELECT MAX(id) FROM users")
                legacy_user_id = cur2.fetchone()[0]

            # Default watchlist for the legacy user
            conn.execute(
                "INSERT INTO user_watchlists (user_id, name, is_default) "
                "VALUES (?, ?, 1)",
                (legacy_user_id, "Default"),
            )
            cur = conn.execute("SELECT MAX(id) FROM user_watchlists")
            default_wl_id = cur.fetchone()[0]

            # Move legacy tickers
            cur = conn.execute(
                "SELECT ticker, name, notes, added_at FROM watchlist ORDER BY added_at DESC"
            )
            for row in cur.fetchall():
                conn.execute(
                    "INSERT INTO watchlist_items (watchlist_id, ticker, name, notes, added_at) "
                    "VALUES (?, ?, ?, ?, ?)",
                    (default_wl_id, row[0], row[1], row[2], row[3]),
                )

            # Default preferences
            conn.execute(
                "INSERT INTO user_preferences (user_id, theme, language) VALUES (?, ?, ?)",
                (legacy_user_id, "dark", "pl"),
            )
        except Exception:
            # Migration is best-effort; never block startup
            pass

    # ------------------------------------------------------------------ #
    # User management
    # ------------------------------------------------------------------ #
    def create_user(
        self,
        username: str,
        email: str,
        password_hash: str,
        role: str = "user",
    ) -> dict:
        """Create a new user and return the new user id."""
        try:
            with sqlite3.connect(self.db_path) as conn:
                cur = conn.execute(
                    "INSERT INTO users (username, email, password_hash, role) "
                    "VALUES (?, ?, ?, ?)",
                    (username, email, password_hash, role),
                )
                conn.commit()
                new_id = cur.lastrowid

                # Default watchlist + preferences
                conn.execute(
                    "INSERT INTO user_watchlists (user_id, name, is_default) "
                    "VALUES (?, ?, 1)",
                    (new_id, "Default"),
                )
                conn.execute(
                    "INSERT INTO user_preferences (user_id, theme, language) "
                    "VALUES (?, 'dark', 'pl')",
                    (new_id,),
                )
                conn.commit()
            return {"success": True, "user_id": new_id, "username": username}
        except sqlite3.IntegrityError as e:
            return {"success": False, "error": str(e)}
        except Exception as e:
            return {"success": False, "error": str(e)}

    def get_user_by_username(self, username: str) -> Optional[dict]:
        try:
            with sqlite3.connect(self.db_path) as conn:
                conn.row_factory = sqlite3.Row
                cur = conn.execute(
                    "SELECT id, username, email, password_hash, role, is_active "
                    "FROM users WHERE username = ?",
                    (username,),
                )
                row = cur.fetchone()
                return dict(row) if row else None
        except Exception:
            return None

    def get_user_by_id(self, user_id: int) -> Optional[dict]:
        try:
            with sqlite3.connect(self.db_path) as conn:
                conn.row_factory = sqlite3.Row
                cur = conn.execute(
                    "SELECT id, username, email, role, is_active, created_at "
                    "FROM users WHERE id = ?",
                    (user_id,),
                )
                row = cur.fetchone()
                return dict(row) if row else None
        except Exception:
            return None

    # ------------------------------------------------------------------ #
    # Preferences
    # ------------------------------------------------------------------ #
    def get_preferences(self, user_id: int) -> dict:
        try:
            with sqlite3.connect(self.db_path) as conn:
                conn.row_factory = sqlite3.Row
                cur = conn.execute(
                    "SELECT theme, default_algorithm, default_horizon, "
                    "email_alerts, telegram_alerts, auto_refresh_seconds, language "
                    "FROM user_preferences WHERE user_id = ?",
                    (user_id,),
                )
                row = cur.fetchone()
                if row is None:
                    return {
                        "success": False,
                        "error": "No preferences for user",
                    }
                return {"success": True, "preferences": dict(row)}
        except Exception as e:
            return {"success": False, "error": str(e)}

    def update_preferences(self, user_id: int, prefs: dict) -> dict:
        try:
            fields = []
            values: List = []
            allowed = {
                "theme": "theme",
                "default_algorithm": "default_algorithm",
                "default_horizon": "default_horizon",
                "email_alerts": "email_alerts",
                "telegram_alerts": "telegram_alerts",
                "auto_refresh_seconds": "auto_refresh_seconds",
                "language": "language",
            }
            for key, col in allowed.items():
                if key in prefs:
                    fields.append(f"{col} = ?")
                    values.append(prefs[key])
            if not fields:
                return {"success": False, "error": "No updatable fields"}
            values.append(user_id)
            with sqlite3.connect(self.db_path) as conn:
                conn.execute(
                    f"UPDATE user_preferences SET {', '.join(fields)}, "
                    f"updated_at = CURRENT_TIMESTAMP WHERE user_id = ?",
                    values,
                )
                conn.commit()
            return {"success": True}
        except Exception as e:
            return {"success": False, "error": str(e)}

    # ------------------------------------------------------------------ #
    # Alpaca API credentials (per user)
    # ------------------------------------------------------------------ #
    def get_alpaca_credentials(self, user_id: int) -> dict:
        """Zwraca klucze Alpaca dla użytkownika.

        Domyślnie pościłowania pobierane są z pliku .env
        (ALPACA_API_KEY_ID / ALPACA_API_SECRET_KEY). Jeśli użytkownik
        nadpisze je we własnościach (DB), wartości z DB mają
        pierwsześstwo. Sekret zwracany jest w pełnej formie tylko dla
        wartości domyślnych z .env; dla kluczy zapisanych w DB zwracany
        jest tylko sygnał secret_set (sekret pozostaje maskowany).
        """
        try:
            env_key_id = (os.getenv("ALPACA_API_KEY_ID") or "").strip()
            env_secret = (os.getenv("ALPACA_API_SECRET_KEY") or "").strip()

            row = None
            with sqlite3.connect(self.db_path) as conn:
                conn.row_factory = sqlite3.Row
                cur = conn.execute(
                    "SELECT alpaca_api_key_id, alpaca_api_secret_key "
                    "FROM user_preferences WHERE user_id = ?",
                    (user_id,),
                )
                row = cur.fetchone()

            if row is not None:
                db_key_id = (row["alpaca_api_key_id"] or "").strip()
                db_secret = (row["alpaca_api_secret_key"] or "").strip()
                if db_key_id:
                    return {
                        "success": True,
                        "has_credentials": bool(db_key_id and db_secret),
                        "api_key_id": db_key_id,
                        # Sekret zapisany w DB pozostaje maskowany
                        "secret_key": "",
                        "secret_set": bool(db_secret),
                        "source": "db",
                    }

            # Fallback do .env (domyślne ustawienia) gdy brak poścień w DB
            return {
                "success": True,
                "has_credentials": bool(env_key_id and env_secret),
                "api_key_id": env_key_id,
                "secret_key": env_secret,
                "secret_set": bool(env_secret),
                "source": "env",
            }
        except Exception as e:
            return {"success": False, "error": str(e)}

    def set_alpaca_credentials(
        self, user_id: int, api_key_id: str, secret_key: str
    ) -> dict:
        """Zapisuje klucze Alpaca dla użytkownika."""
        try:
            with sqlite3.connect(self.db_path) as conn:
                conn.execute(
                    """
                    INSERT INTO user_preferences
                        (user_id, alpaca_api_key_id, alpaca_api_secret_key, updated_at)
                    VALUES (?, ?, ?, CURRENT_TIMESTAMP)
                    ON CONFLICT(user_id) DO UPDATE SET
                        alpaca_api_key_id = excluded.alpaca_api_key_id,
                        alpaca_api_secret_key = excluded.alpaca_api_secret_key,
                        updated_at = CURRENT_TIMESTAMP
                    """,
                    (user_id, api_key_id, secret_key),
                )
                conn.commit()
            return {"success": True}
        except Exception as e:
            return {"success": False, "error": str(e)}

    # ------------------------------------------------------------------ #
    # Watchlists (new schema, per user)
    # ------------------------------------------------------------------ #
    def _ensure_default_watchlist(self, conn, user_id: int) -> int:
        cur = conn.execute(
            "SELECT id FROM user_watchlists WHERE user_id = ? AND is_default = 1",
            (user_id,),
        )
        row = cur.fetchone()
        if row:
            return row[0]
        cur = conn.execute(
            "INSERT INTO user_watchlists (user_id, name, is_default) VALUES (?, 'Default', 1)",
            (user_id,),
        )
        conn.commit()
        return cur.lastrowid

    def list_watchlists(self, user_id: int) -> dict:
        try:
            with sqlite3.connect(self.db_path) as conn:
                conn.row_factory = sqlite3.Row
                cur = conn.execute(
                    "SELECT id, name, is_default, created_at, updated_at "
                    "FROM user_watchlists WHERE user_id = ? ORDER BY is_default DESC, name",
                    (user_id,),
                )
                lists = [dict(r) for r in cur.fetchall()]
            return {"success": True, "watchlists": lists}
        except Exception as e:
            return {"success": False, "error": str(e)}

    def create_watchlist(self, user_id: int, name: str) -> dict:
        try:
            with sqlite3.connect(self.db_path) as conn:
                cur = conn.execute(
                    "INSERT INTO user_watchlists (user_id, name, is_default) "
                    "VALUES (?, ?, 0)",
                    (user_id, name),
                )
                conn.commit()
                return {"success": True, "watchlist_id": cur.lastrowid, "name": name}
        except sqlite3.IntegrityError as e:
            return {"success": False, "error": str(e)}
        except Exception as e:
            return {"success": False, "error": str(e)}

    def _resolve_watchlist_id(
        self, conn, user_id: int, watchlist_name: Optional[str] = None
    ) -> int:
        if watchlist_name:
            cur = conn.execute(
                "SELECT id FROM user_watchlists WHERE user_id = ? AND name = ?",
                (user_id, watchlist_name),
            )
            row = cur.fetchone()
            if row:
                return row[0]
            # auto-create
            cur = conn.execute(
                "INSERT INTO user_watchlists (user_id, name, is_default) VALUES (?, ?, 0)",
                (user_id, watchlist_name),
            )
            conn.commit()
            return cur.lastrowid
        return self._ensure_default_watchlist(conn, user_id)

    # ------------------------------------------------------------------ #
    # Public API (user-scoped when user_id is set, legacy otherwise)
    # ------------------------------------------------------------------ #
    def add_stock(
        self,
        ticker: str,
        name: Optional[str] = None,
        notes: str = "",
        watchlist_name: Optional[str] = None,
    ) -> dict:
        """Add stock to watch list (user-scoped if user_id set)."""
        try:
            if self.user_id is not None:
                with sqlite3.connect(self.db_path) as conn:
                    wl_id = self._resolve_watchlist_id(
                        conn, self.user_id, watchlist_name
                    )
                    conn.execute(
                        "INSERT INTO watchlist_items (watchlist_id, ticker, name, notes) "
                        "VALUES (?, ?, ?, ?)",
                        (wl_id, ticker.upper(), name, notes),
                    )
                    conn.commit()
                return {
                    "success": True,
                    "ticker": ticker,
                    "action": "added",
                    "user_id": self.user_id,
                }
            with sqlite3.connect(self.db_path) as conn:
                conn.execute(
                    "INSERT INTO watchlist (ticker, name, notes) VALUES (?, ?, ?)",
                    (ticker.upper(), name, notes),
                )
                conn.commit()
            return {"success": True, "ticker": ticker, "action": "added"}
        except sqlite3.IntegrityError:
            return {"success": False, "error": f"{ticker} already in watch list"}
        except Exception as e:
            return {"success": False, "error": str(e)}

    def remove_stock(
        self, ticker: str, watchlist_name: Optional[str] = None
    ) -> dict:
        """Remove stock from watch list (user-scoped if user_id set)."""
        try:
            if self.user_id is not None:
                with sqlite3.connect(self.db_path) as conn:
                    wl_id = self._resolve_watchlist_id(
                        conn, self.user_id, watchlist_name
                    )
                    cur = conn.execute(
                        "DELETE FROM watchlist_items WHERE watchlist_id = ? AND ticker = ?",
                        (wl_id, ticker.upper()),
                    )
                    conn.commit()
                    if cur.rowcount == 0:
                        return {
                            "success": False,
                            "error": f"{ticker} not in watch list",
                        }
                return {
                    "success": True,
                    "ticker": ticker,
                    "action": "removed",
                    "user_id": self.user_id,
                }
            with sqlite3.connect(self.db_path) as conn:
                cursor = conn.execute(
                    "DELETE FROM watchlist WHERE ticker = ?", (ticker.upper(),)
                )
                conn.commit()
                if cursor.rowcount == 0:
                    return {"success": False, "error": f"{ticker} not in watch list"}
            return {"success": True, "ticker": ticker, "action": "removed"}
        except Exception as e:
            return {"success": False, "error": str(e)}

    def get_watchlist(
        self, watchlist_name: Optional[str] = None
    ) -> dict:
        """Get current watch list (user-scoped if user_id set)."""
        try:
            if self.user_id is not None:
                with sqlite3.connect(self.db_path) as conn:
                    conn.row_factory = sqlite3.Row
                    wl_id = self._resolve_watchlist_id(
                        conn, self.user_id, watchlist_name
                    )
                    cur = conn.execute(
                        "SELECT ticker, name, notes, added_at FROM watchlist_items "
                        "WHERE watchlist_id = ? ORDER BY added_at DESC",
                        (wl_id,),
                    )
                    stocks = [dict(r) for r in cur.fetchall()]
                    cur2 = conn.execute(
                        "SELECT name FROM user_watchlists WHERE id = ?",
                        (wl_id,),
                    )
                    wl_name = cur2.fetchone()[0] if cur2.fetchone() else watchlist_name
                return {
                    "success": True,
                    "stocks": stocks,
                    "count": len(stocks),
                    "watchlist": wl_name or "Default",
                    "user_id": self.user_id,
                }
            with sqlite3.connect(self.db_path) as conn:
                conn.row_factory = sqlite3.Row
                cursor = conn.execute(
                    "SELECT ticker, name, notes, added_at FROM watchlist ORDER BY added_at DESC"
                )
                stocks = [
                    {
                        "ticker": row["ticker"],
                        "name": row["name"],
                        "notes": row["notes"],
                        "added_at": row["added_at"],
                    }
                    for row in cursor.fetchall()
                ]
            return {"success": True, "stocks": stocks, "count": len(stocks)}
        except Exception as e:
            return {"success": False, "error": str(e)}

    def get_tickers(
        self, watchlist_name: Optional[str] = None
    ) -> List[str]:
        """Get list of tickers in watch list (user-scoped if user_id set)."""
        try:
            if self.user_id is not None:
                with sqlite3.connect(self.db_path) as conn:
                    wl_id = self._resolve_watchlist_id(
                        conn, self.user_id, watchlist_name
                    )
                    cursor = conn.execute(
                        "SELECT ticker FROM watchlist_items WHERE watchlist_id = ? "
                        "ORDER BY added_at DESC",
                        (wl_id,),
                    )
                    return [row[0] for row in cursor.fetchall()]
            with sqlite3.connect(self.db_path) as conn:
                cursor = conn.execute("SELECT ticker FROM watchlist ORDER BY added_at DESC")
                return [row[0] for row in cursor.fetchall()]
        except Exception:
            return []

    def clear_watchlist(
        self, watchlist_name: Optional[str] = None
    ) -> dict:
        """Clear all stocks from watch list (user-scoped if user_id set)."""
        try:
            if self.user_id is not None:
                with sqlite3.connect(self.db_path) as conn:
                    wl_id = self._resolve_watchlist_id(
                        conn, self.user_id, watchlist_name
                    )
                    conn.execute(
                        "DELETE FROM watchlist_items WHERE watchlist_id = ?",
                        (wl_id,),
                    )
                    conn.commit()
                return {
                    "success": True,
                    "action": "cleared",
                    "user_id": self.user_id,
                }
            with sqlite3.connect(self.db_path) as conn:
                conn.execute("DELETE FROM watchlist")
                conn.commit()
            return {"success": True, "action": "cleared"}
        except Exception as e:
            return {"success": False, "error": str(e)}
