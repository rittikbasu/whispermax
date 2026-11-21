import argparse
from contextlib import contextmanager
import importlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


LIMITS = {"short": (862, 45), "long": (1835, 88)}


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid arguments; see --help.\n")


@contextmanager
def quiet():
    # Keep dependency output muted through shutdown, including buffered native writes.
    with os.fdopen(os.dup(1), "w") as stdout, os.fdopen(os.dup(2), "w") as stderr:
        with open(os.devnull, "wb") as sink:
            os.dup2(sink.fileno(), 1)
            os.dup2(sink.fileno(), 2)
        yield stdout, stderr


def clip_path(value):
    if not isinstance(value, str) or not Path(value).is_absolute() or any(c in value for c in "\0\r\n"):
        raise ValueError
    return value


def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError
    return result


def references(corpus, exclude_long_id):
    lists = {
        name: [clip_path(line) for line in (corpus / f"{name}-list.txt").read_text(encoding="utf-8").splitlines()]
        for name in LIMITS
    }
    if any(not paths or len({os.path.normpath(path) for path in paths}) != len(paths) for paths in lists.values()):
        raise ValueError

    short_paths = set(lists["short"])
    long_paths = set(lists["long"])
    targets = {"short": {}, "long": {}}
    single_paths = set()
    excluded = None
    rows = json.loads((corpus / "clips.json").read_text(encoding="utf-8"), object_pairs_hook=unique_keys)
    if not isinstance(rows, list):
        raise ValueError

    def add(target, path, reference):
        if path in target or not isinstance(reference, str) or not reference.strip():
            raise ValueError
        target[path] = reference

    for row in rows:
        path = clip_path(row["path"])
        kind = row["kind"]
        if kind not in ("single", "concat"):
            raise ValueError
        add(targets["long"], path, row["reference"])
        if kind == "single":
            single_paths.add(path)
        if exclude_long_id is not None and row.get("id") == exclude_long_id:
            if excluded is not None or kind != "single" or path not in long_paths:
                raise ValueError
            excluded = path
        if kind == "concat":
            parts = row["constituents"]
            if not isinstance(parts, list) or not parts:
                raise ValueError
            for part in parts:
                path = clip_path(part["path"])
                if path not in targets["short"]:
                    add(targets["short"], path, part["reference"])
                elif targets["short"][path] != part["reference"]:
                    raise ValueError

    if targets["short"].keys() != short_paths or targets["long"].keys() != long_paths:
        raise ValueError
    if any(targets["short"][p] != targets["long"][p] for p in short_paths & long_paths):
        raise ValueError
    if exclude_long_id is not None and excluded is None:
        raise ValueError
    listed = {name: {path: targets[name][path] for path in paths} for name, paths in lists.items()}
    return listed, excluded, single_paths


def normalizer(parent):
    package = parent / "open_asr_normalizer"
    if not package.is_dir():
        raise ValueError
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(parent))
    module = importlib.import_module("open_asr_normalizer.normalizer")
    if not Path(module.__file__).resolve().is_relative_to(package.resolve()):
        raise ValueError
    return module.EnglishTextNormalizer()


def recognize(args, work, name, paths, env):
    listing = work / f"{name}-list.txt"
    output = work / f"{name}.jsonl"
    listing.write_text("".join(f"{path}\n" for path in paths), encoding="utf-8")
    subprocess.run(
        [args.runner, "--model-dir", args.model_dir, "--list", listing, "--out", output, "--repeats", "1"],
        cwd=work, env=env, stdin=subprocess.DEVNULL, check=True,
    )
    texts = {}
    meta = 0
    with output.open(encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line, object_pairs_hook=unique_keys)
            if row["kind"] == "meta":
                meta += 1
            elif row["kind"] == "clip":
                path, value = row["path"], row["text"]
                if not isinstance(path, str) or path not in paths or path in texts or not isinstance(value, str):
                    raise ValueError
                texts[path] = value
            else:
                raise ValueError
    if meta != 1 or texts.keys() != paths.keys():
        raise ValueError
    return [texts[path] for path in paths]


def word_errors(reference, hypothesis):
    if reference == hypothesis:
        return 0
    previous = list(range(len(hypothesis) + 1))
    for i, ref_word in enumerate(reference, 1):
        current = [i]
        for j, hyp_word in enumerate(hypothesis, 1):
            current.append(min(current[-1] + 1, previous[j] + 1, previous[j - 1] + (ref_word != hyp_word)))
        previous = current
    return previous[-1]


def main():
    parser = Parser(
        prog="speech-accuracy", description="Check speech accuracy against fixed short and long reference sets.",
        allow_abbrev=False,
    )
    parser.add_argument("--runner", type=Path, required=True, help="path to the local runner executable")
    parser.add_argument("--model-dir", type=Path, required=True, help="path to the local model directory")
    parser.add_argument("--corpus-dir", type=Path, required=True, help="path to the corpus lists and clips.json")
    parser.add_argument("--normalizer-parent", type=Path, required=True, help="directory containing the pinned open_asr_normalizer")
    parser.add_argument("--dictionary", type=Path, help="fixed JSON array of production dictionary entries (ISO 8601 dates)")
    parser.add_argument("--exclude-long-id", help="omit one listed single from scoring if another listed single has the same normalized reference")
    args = parser.parse_args()

    with quiet() as (stdout, stderr):
        os.umask(0o077)
        stage = "input"
        scores = {}
        try:
            for key in ("runner", "model_dir", "corpus_dir", "normalizer_parent", "dictionary"):
                value = getattr(args, key)
                if value is not None:
                    setattr(args, key, value.resolve(strict=True))
            if not args.runner.is_file() or not os.access(args.runner, os.X_OK) or not args.model_dir.is_dir():
                raise ValueError
            refs, excluded, single_paths = references(args.corpus_dir, args.exclude_long_id)

            stage = "normalizer setup"
            normalize = normalizer(args.normalizer_parent)
            for name, (expected, _) in LIMITS.items():
                stage = f"{name} reference scoring"
                refs[name] = {path: normalize(ref).split() for path, ref in refs[name].items()}
                if name == "long" and excluded is not None and not any(
                    path != excluded and path in single_paths and ref == refs[name][excluded]
                    for path, ref in refs[name].items()
                ):
                    raise ValueError
                if sum(len(ref) for path, ref in refs[name].items() if name != "long" or path != excluded) != expected:
                    raise ValueError

            stage = "polish setup"
            with tempfile.TemporaryDirectory() as directory:
                work = Path(directory)
                env = {**os.environ, "TMPDIR": str(work)}
                script = Path(__file__).resolve()
                polish = [work / "polish"]
                subprocess.run(
                    ["swiftc", "-module-cache-path", work / "modules", "-o", polish[0],
                     script.parents[1] / "Engine/Sources/Engine/Polish.swift", script.with_suffix(".swift")],
                    cwd=work, env=env, stdin=subprocess.DEVNULL, check=True,
                )
                if args.dictionary is not None:
                    polish.append(args.dictionary)

                for name in LIMITS:
                    stage = f"{name} runner"
                    raw = recognize(args, work, name, refs[name], env)
                    stage = f"{name} hypothesis scoring"
                    result = subprocess.run(
                        polish, input=json.dumps(raw), stdout=subprocess.PIPE,
                        encoding="utf-8", cwd=work, env=env, check=True,
                    )
                    texts = json.loads(result.stdout)
                    if not isinstance(texts, list) or len(texts) != len(raw) or any(not isinstance(t, str) for t in texts):
                        raise ValueError
                    scores[name] = sum(
                        word_errors(ref, normalize(hyp).split())
                        for (path, ref), hyp in zip(refs[name].items(), texts) if name != "long" or path != excluded
                    )
        except (Exception, SystemExit):
            print(f"Accuracy check failed: {stage}.", file=stderr)
            return 1
        except KeyboardInterrupt:
            print("Accuracy check interrupted.", file=stderr)
            return 1

        for name, (words, budget) in LIMITS.items():
            print(f"{name}: {scores[name]} errors / {words} reference words (limit {budget})", file=stdout)
        return int(any(scores[name] > budget for name, (_, budget) in LIMITS.items()))


if __name__ == "__main__":
    # Let subprocess.run reap its child and TemporaryDirectory remove private results.
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    sys.exit(main())
