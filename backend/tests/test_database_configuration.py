import pytest

from backend.app.core.database import database_urls_from_environment


@pytest.fixture(autouse=True)
def clear_database_environment(monkeypatch):
    for key in ("ENV", "RENDER", "DATABASE_URL", "DATABASE_URL_DIRECT"):
        monkeypatch.delenv(key, raising=False)


def test_sqlite_remains_available_for_local_development(monkeypatch):
    monkeypatch.setenv("RENDER", "false")
    assert database_urls_from_environment() == ("sqlite:///./twoofus.db", "")


@pytest.mark.parametrize("environment_flag", ["ENV", "RENDER"])
@pytest.mark.parametrize("url", ["", "  ", "sqlite:///:memory:", "mysql://localhost/app", "invalid"])
def test_production_rejects_missing_or_non_postgres_url(monkeypatch, environment_flag, url):
    monkeypatch.setenv(environment_flag, "Production" if environment_flag == "ENV" else "true")
    monkeypatch.setenv("DATABASE_URL", url)

    with pytest.raises(RuntimeError, match="^DATABASE_URL must be a PostgreSQL"):
        database_urls_from_environment()


def test_production_accepts_existing_postgres_url_without_a_direct_url(monkeypatch):
    monkeypatch.setenv("RENDER", "true")
    monkeypatch.setenv("DATABASE_URL", " postgres://db.example.test/app?sslmode=require ")

    assert database_urls_from_environment() == (
        "postgresql://db.example.test/app?sslmode=require", ""
    )


def test_production_requires_a_postgres_migration_url_if_supplied(monkeypatch):
    monkeypatch.setenv("ENV", "production")
    monkeypatch.setenv("DATABASE_URL", "postgresql+psycopg2://db.example.test/app")
    monkeypatch.setenv("DATABASE_URL_DIRECT", "sqlite:///:memory:")

    with pytest.raises(RuntimeError, match="^DATABASE_URL_DIRECT must be a PostgreSQL"):
        database_urls_from_environment()
