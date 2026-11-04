"""The README findings block must match what the database says now."""
from pipeline import config, report


def test_readme_findings_are_current(loaded):
    readme = (config.ROOT / "README.md").read_text()
    assert report.render_readme(loaded.connection) == readme, \
        "README findings are stale: run python -m pipeline.report"


def test_readme_block_is_present():
    readme = (config.ROOT / "README.md").read_text()
    assert report.START in readme and report.END in readme
