"""Writes dataset/schema/*.schema.json and dataset/DATA_DICTIONARY.md from experiments/schema.py."""
from harness.env import ROOT
from .schema import data_dictionary, write_json_schemas

if __name__ == "__main__":
    write_json_schemas(ROOT / "dataset" / "schema")
    (ROOT / "dataset" / "DATA_DICTIONARY.md").write_text(data_dictionary())
    print("schema written")
