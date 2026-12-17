"""Generated-output language shared by recording metadata and LLM prompts."""

from typing import Literal

OutputLanguage = Literal["en", "de"]

_LANGUAGE_NAMES: dict[OutputLanguage, str] = {
    "en": "English",
    "de": "German",
}


def generated_output_language_instruction(
    output_language: OutputLanguage | None,
    legacy_automatic_rule: str,
) -> str:
    """Return an explicit target-language rule or a stage's legacy rule."""
    if output_language is None:
        return legacy_automatic_rule
    return (
        "Output language rule: write every generated text field in "
        f"{_LANGUAGE_NAMES[output_language]}, regardless of the transcript language. "
        "Preserve proper names, quoted wording, and technical terms when appropriate."
    )
