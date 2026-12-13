import io

import pytest
from sqlalchemy import create_engine
from sqlalchemy.orm import Session

from backend.app.services.storage import DatabaseStorage, _create_storage_backend, upload_chunks


def test_upload_survives_restart_and_failed_replacement(tmp_path):
    url = f"sqlite:///{tmp_path / 'uploads.db'}"
    engine = create_engine(url)
    upload_chunks.create(engine)
    key = "media/audio/test.m4a"
    payload = bytes(range(256)) * 5000
    with Session(engine) as db:
        DatabaseStorage(db).put(key, io.BytesIO(payload), "audio/mp4")
        db.commit()
    engine.dispose()

    engine = create_engine(url)
    with Session(engine) as db:
        storage = DatabaseStorage(db)
        storage.put(key, b"replacement")
        db.rollback()
        chunks, mime, size = storage.get_stream("uploads/" + key)
        assert (mime, size) == ("audio/mp4", len(payload))
        assert b"".join(chunks) == payload
        storage.delete(key)
        db.rollback()
        assert storage.exists(key)
        storage.delete(key)
        db.commit()
    with Session(engine) as db:
        assert DatabaseStorage(db).get_stream(key) is None
    engine.dispose()


def test_production_never_falls_back_to_disk(monkeypatch):
    monkeypatch.setenv("RENDER", "true")
    monkeypatch.delenv("STORAGE_BACKEND", raising=False)
    assert _create_storage_backend() is None
    monkeypatch.delenv("S3_SECRET_ACCESS_KEY", raising=False)
    for backend in ("local", "typo", "s3"):
        monkeypatch.setenv("STORAGE_BACKEND", backend)
        with pytest.raises(RuntimeError):
            _create_storage_backend()
