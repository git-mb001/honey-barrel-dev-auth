"""ML model for stock prediction."""
import json
import pickle
from datetime import datetime
from pathlib import Path
from typing import Optional, Tuple

import numpy as np
import pandas as pd
from sklearn.ensemble import HistGradientBoostingClassifier, RandomForestClassifier
from sklearn.model_selection import train_test_split
from sklearn.preprocessing import StandardScaler

from config import MODEL_DIR, MIN_DATA_POINTS, TRAIN_TEST_SPLIT as SPLIT_RATIO
from feature_engineering import calculate_technical_indicators, create_labels, prepare_features

# All selectable algorithms. "ensemble" trains XGBoost + HistGB and blends
# their predict_proba outputs (simple average). Names are normalized by
# normalize_algorithm() so UI/env values like "XGB", "hist-gb" also work.
SUPPORTED_ALGORITHMS = ("xgboost", "histgb", "random_forest", "ensemble")
DEFAULT_ALGORITHM = "xgboost"

_ALGO_ALIASES = {
    "xgb": "xgboost",
    "xgbclassifier": "xgboost",
    "hist_gb": "histgb",
    "hist-gb": "histgb",
    "histgradientboosting": "histgb",
    "hist_gradient_boosting": "histgb",
    "rf": "random_forest",
    "randomforest": "random_forest",
    "random-forest": "random_forest",
    "blend": "ensemble",
    "xgb_histgb": "ensemble",
    "histgb_xgb": "ensemble",
}


def normalize_algorithm(value) -> str:
    """Map arbitrary UI/env input to a supported algorithm name."""
    raw = str(value or "").strip().lower().replace("-", "_").replace(" ", "_")
    if not raw:
        return DEFAULT_ALGORITHM
    if raw in SUPPORTED_ALGORITHMS:
        return raw
    if raw in _ALGO_ALIASES:
        return _ALGO_ALIASES[raw]
    return DEFAULT_ALGORITHM


def _build_classifier(algorithm: str):
    """Instantiate a single (non-ensemble) classifier."""
    if algorithm == "histgb":
        return HistGradientBoostingClassifier(
            max_iter=200, max_depth=8, learning_rate=0.08,
            l2_regularization=1.0, early_stopping=True,
            validation_fraction=0.15, random_state=42,
        )
    if algorithm == "random_forest":
        return RandomForestClassifier(
            n_estimators=100, max_depth=10, random_state=42, n_jobs=-1
        )
    # xgboost (default single model)
    try:
        import xgboost as xgb

        return xgb.XGBClassifier(
            n_estimators=100, max_depth=10, random_state=42, n_jobs=-1
        )
    except ImportError:
        # Fallback to Random Forest if XGBoost not available
        return RandomForestClassifier(
            n_estimators=100, max_depth=10, random_state=42, n_jobs=-1
        )


def _actual_algorithm(algorithm: str, model) -> str:
    """Best-effort real algorithm name (covers xgboost->RF import fallback)."""
    name = type(model).__name__
    if "HistGradientBoosting" in name:
        return "histgb"
    if "RandomForest" in name:
        return "random_forest"
    if "XGB" in name:
        return "xgboost"
    return algorithm


class StockPredictor:
    """ML model for stock price movement prediction."""

    def __init__(self, algorithm: str = "xgboost"):
        self.algorithm = normalize_algorithm(algorithm)
        self.model = None
        self.scaler = StandardScaler()
        self.feature_names = None
        self.models = {}  # Per-ticker models (single model or {"members": [...]} for ensemble)
        self.scalers = {}  # Per-ticker scalers
        self.feature_names_by_ticker = {}  # Per-ticker training feature order
        self.algorithm_by_ticker = {}  # Per-ticker effective algorithm (incl. ensemble members)

    def train(
        self, df: pd.DataFrame, ticker: str, fundamentals: dict = None
    ) -> dict:
        """Train model on historical data."""
        ticker = ticker.upper()
        if len(df) < MIN_DATA_POINTS:
            return {
                "success": False,
                "error": f"Insufficient data: {len(df)} rows, need {MIN_DATA_POINTS}",
            }

        try:
            # Add technical indicators
            df_enriched = calculate_technical_indicators(df)

            # Prepare features
            features = prepare_features(df_enriched, fundamentals)

            # Create labels
            labels = create_labels(df_enriched)

            # Align features and labels by index
            common_index = features.index.intersection(labels.index)
            features = features.loc[common_index]
            labels = labels.loc[common_index]

            if len(features) < MIN_DATA_POINTS:
                return {
                    "success": False,
                    "error": f"Insufficient data after processing: {len(features)} rows",
                }

            # Store feature names
            self.feature_names = features.columns.tolist()

            # Split data
            X_train, X_test, y_train, y_test = train_test_split(
                features, labels, test_size=1 - SPLIT_RATIO, shuffle=False
            )

            # Scale features
            scaler = StandardScaler()
            X_train_scaled = scaler.fit_transform(X_train)
            X_test_scaled = scaler.transform(X_test)

            # Train model
            # Ensure we have all classes (add dummy samples if needed for multi-class)
            unique_classes = set(y_train)
            if len(unique_classes) < 3:
                # Add synthetic samples for missing classes to ensure all classes are present
                missing_classes = set([0, 1, 2]) - unique_classes
                for cls in missing_classes:
                    dummy_sample = X_train_scaled[0:1] * 0  # Create zero vector
                    X_train_scaled = np.vstack([X_train_scaled, dummy_sample])
                    y_train = pd.concat([y_train, pd.Series([cls])], ignore_index=True)
            
            if self.algorithm == "ensemble":
                members = []
                for member_algo in ("xgboost", "histgb"):
                    member = _build_classifier(member_algo)
                    member.fit(X_train_scaled, y_train)
                    members.append({"algorithm": _actual_algorithm(member_algo, member), "model": member})
                model = {"members": members}
                train_score = float(np.mean([m["model"].score(X_train_scaled, y_train) for m in members]))
                test_score = float(np.mean([m["model"].score(X_test_scaled, y_test) for m in members]))
            else:
                model = _build_classifier(self.algorithm)

                model.fit(X_train_scaled, y_train)

                # Evaluate
                train_score = model.score(X_train_scaled, y_train)
                test_score = model.score(X_test_scaled, y_test)

            # Store per-ticker model
            self.models[ticker] = model
            self.scalers[ticker] = scaler
            self.feature_names_by_ticker[ticker] = self.feature_names
            if isinstance(model, dict) and model.get("members"):
                self.algorithm_by_ticker[ticker] = "ensemble(" + "+".join(
                    m["algorithm"] for m in model["members"]
                ) + ")"
            else:
                self.algorithm_by_ticker[ticker] = _actual_algorithm(self.algorithm, model)

            # Save model
            self._save_model(ticker, model, scaler)

            return {
                "success": True,
                "ticker": ticker,
                "algorithm": self.algorithm_by_ticker[ticker],
                "train_score": float(train_score),
                "test_score": float(test_score),
                "samples": len(features),
                "features": self.feature_names,
                "trained_at": datetime.now().isoformat(),
            }

        except Exception as e:
            import traceback
            traceback.print_exc()
            return {"success": False, "error": str(e)}

    def predict(
        self, df: pd.DataFrame, ticker: str, fundamentals: dict = None
    ) -> dict:
        """Generate prediction for a stock."""
        try:
            ticker = ticker.upper()
            # Load model if not in memory
            if ticker not in self.models:
                self._load_model(ticker)

            if ticker not in self.models:
                train_result = self.train(df, ticker, fundamentals)
                if not train_result.get("success"):
                    return train_result

            model = self.models[ticker]
            scaler = self.scalers[ticker]

            # Prepare features from latest data
            df_enriched = calculate_technical_indicators(df)
            features = prepare_features(df_enriched, fundamentals)

            # Keep compatibility with previously trained models by matching
            # training feature schema/order loaded from metadata.
            expected_features = self.feature_names_by_ticker.get(ticker)
            if expected_features:
                for feature_name in expected_features:
                    if feature_name not in features.columns:
                        features[feature_name] = 0.5
                features = features.reindex(columns=expected_features, fill_value=0.5)
                features = features.fillna(0.5)

            if len(features) == 0:
                return {"success": False, "error": "No valid features to predict"}

            # Use latest data point
            latest_features = features.iloc[-1:].values
            latest_features_scaled = scaler.transform(latest_features)

            # Get prediction (ensemble members vote by averaged probabilities)
            if isinstance(model, dict) and model.get("members"):
                probas = [m["model"].predict_proba(latest_features_scaled)[0] for m in model["members"]]
                # Align to 3 classes (SELL=0, HOLD=1, BUY=2) then average.
                aligned = []
                for proba, member in zip(probas, model["members"]):
                    classes = list(getattr(member["model"], "classes_", [0, 1, 2]))
                    full = [0.0, 0.0, 0.0]
                    for cls, p in zip(classes, proba):
                        if int(cls) in (0, 1, 2):
                            full[int(cls)] = float(p)
                    total = sum(full) or 1.0
                    aligned.append([v / total for v in full])
                probabilities = [float(sum(col) / len(aligned)) for col in zip(*aligned)]
                prediction = int(np.argmax(probabilities))
            else:
                prediction = model.predict(latest_features_scaled)[0]
                probabilities = model.predict_proba(latest_features_scaled)[0]

            # Map to action (0=SELL, 1=HOLD, 2=BUY)
            action_map = {0: "SELL", 1: "HOLD", 2: "BUY"}
            action = action_map.get(prediction, "HOLD")

            # Get confidence (highest probability)
            confidence = max(probabilities) if probabilities is not None else 0.0

            if isinstance(model, dict) and model.get("members"):
                effective_algo = self.algorithm_by_ticker.get(ticker, "ensemble")
            else:
                effective_algo = self.algorithm_by_ticker.get(ticker) or _actual_algorithm(self.algorithm, model)
            return {
                "success": True,
                "ticker": ticker,
                "action": action,
                "algorithm": effective_algo,
                "confidence": float(confidence),
                "probabilities": {
                    "BUY": float(probabilities[2]) if len(probabilities) > 2 else 0.0,
                    "HOLD": float(probabilities[1]) if len(probabilities) > 1 else 0.0,
                    "SELL": float(probabilities[0]) if len(probabilities) > 0 else 0.0,
                },
                "latest_price": float(df["Close"].iloc[-1]),
                "timestamp": datetime.now().isoformat(),
            }

        except Exception as e:
            return {"success": False, "error": str(e)}

    def _save_model(self, ticker: str, model, scaler) -> None:
        """Persist model to disk."""
        ticker = ticker.upper()
        if isinstance(model, dict) and model.get("members"):
            algo_tag = self.algorithm_by_ticker.get(ticker, "ensemble")
        else:
            algo_tag = _actual_algorithm(self.algorithm, model)
        model_path = MODEL_DIR / f"{ticker}_{algo_tag}_model.pkl"
        scaler_path = MODEL_DIR / f"{ticker}_{algo_tag}_scaler.pkl"
        legacy_model_path = MODEL_DIR / f"{ticker}_model.pkl"
        legacy_scaler_path = MODEL_DIR / f"{ticker}_scaler.pkl"

        with open(model_path, "wb") as f:
            pickle.dump(model, f)

        with open(scaler_path, "wb") as f:
            pickle.dump(scaler, f)

        # Save metadata
        metadata = {
            "ticker": ticker,
            "algorithm": self.algorithm_by_ticker.get(ticker, algo_tag),
            "requested_algorithm": self.algorithm,
            "features": self.feature_names,
            "saved_at": datetime.now().isoformat(),
        }
        metadata_path = MODEL_DIR / f"{ticker.upper()}_{algo_tag}_metadata.json"
        with open(metadata_path, "w") as f:
            json.dump(metadata, f)
        # Legacy unprefixed copies keep older loaders working.
        try:
            import shutil

            shutil.copyfile(model_path, legacy_model_path)
            shutil.copyfile(scaler_path, legacy_scaler_path)
            shutil.copyfile(metadata_path, MODEL_DIR / f"{ticker.upper()}_metadata.json")
        except OSError:
            pass

    def _candidate_model_files(self, ticker: str):
        """Yield (model_path, scaler_path, metadata_path) newest-first.

        Prefers the currently-selected algorithm, then any other tagged
        files, then the legacy unprefixed pair.
        """
        tagged: list[tuple[Path, Path, Path]] = []
        try:
            for meta_path in sorted(
                MODEL_DIR.glob(f"{ticker}_*_metadata.json"),
                key=lambda p: p.stat().st_mtime,
                reverse=True,
            ):
                stem = meta_path.stem  # e.g. AAPL_histgb_metadata
                if not stem.endswith("_metadata"):
                    continue
                tag = stem[len(ticker) + 1: -len("_metadata")]
                if not tag or tag == "metadata":
                    continue
                tagged.append((
                    MODEL_DIR / f"{ticker}_{tag}_model.pkl",
                    MODEL_DIR / f"{ticker}_{tag}_scaler.pkl",
                    meta_path,
                ))
        except OSError:
            tagged = []
        preferred = [t for t in tagged if f"_{self.algorithm}_" in str(t[0])]
        others = [t for t in tagged if t not in preferred]
        legacy = (
            MODEL_DIR / f"{ticker}_model.pkl",
            MODEL_DIR / f"{ticker}_scaler.pkl",
            MODEL_DIR / f"{ticker}_metadata.json",
        )
        return preferred + others + [legacy]

    def _load_model(self, ticker: str) -> bool:
        """Load model from disk."""
        ticker = ticker.upper()

        for model_path, scaler_path, metadata_path in self._candidate_model_files(ticker):
            if not model_path.exists() or not scaler_path.exists():
                continue
            try:
                with open(model_path, "rb") as f:
                    loaded = pickle.load(f)

                with open(scaler_path, "rb") as f:
                    self.scalers[ticker] = pickle.load(f)

                if metadata_path.exists():
                    with open(metadata_path, "r") as f:
                        metadata = json.load(f)
                    features = metadata.get("features")
                    if isinstance(features, list) and features:
                        self.feature_names_by_ticker[ticker] = features
                    if isinstance(metadata.get("algorithm"), str) and metadata["algorithm"]:
                        self.algorithm_by_ticker[ticker] = metadata["algorithm"]

                self.models[ticker] = loaded
                if isinstance(loaded, dict) and loaded.get("members"):
                    self.algorithm_by_ticker.setdefault(
                        ticker,
                        "ensemble(" + "+".join(
                            m.get("algorithm", "?") for m in loaded["members"]
                        ) + ")",
                    )
                else:
                    self.algorithm_by_ticker.setdefault(
                        ticker, _actual_algorithm(self.algorithm, loaded)
                    )
                return True
            except Exception:
                continue
        return False
