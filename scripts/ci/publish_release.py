#!/usr/bin/env python3
"""同一核心版本复用一个 GitHub Release，上传完整产物后公开。"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess

from generate_distribution_manifests import DEFAULT_REPO, checksum, validate_manifests
from release import MACOS, MANAGERS, Version, release_assets


APPCAST_FILES = {f"appcast-macos-{arch}.xml" for arch in MACOS}


def validate_assets(
    version,
    directory,
    *,
    repository=None,
    allow_partial=False,
    allow_missing_appcast=False,
    force_prerelease=False,
):
    # 任何远程写入前完成整套检查，避免残缺的重跑把已公开的版本改回草稿。
    effective_prerelease = bool(version.prerelease) or bool(force_prerelease)
    allowed_names = set(release_assets(version))
    if effective_prerelease:
        allowed_names.discard(MANAGERS)
    allowed_expected = allowed_names | {f"{name}.sha256" for name in allowed_names}

    files = {path.name: path for path in directory.iterdir()}
    if not files:
        raise ValueError("发布目录中没有产物")

    if allow_partial:
        payload_names = {name for name in files if not name.endswith(".sha256")}
        unknown = payload_names - allowed_names
        if unknown or not payload_names:
            raise ValueError(
                f"发布产物不匹配，多出 {sorted(unknown)}"
                if unknown
                else "发布目录中没有可发布产物"
            )
        expected = payload_names | {f"{name}.sha256" for name in payload_names}
        if files.keys() != expected:
            raise ValueError(
                f"发布产物不匹配，缺少 {sorted(expected - files.keys())}，"
                f"多出 {sorted(files.keys() - expected)}"
            )
        names_to_verify = payload_names
    else:
        required_names = set(allowed_names)
        if allow_missing_appcast:
            required_names -= APPCAST_FILES
        required_expected = required_names | {f"{name}.sha256" for name in required_names}
        missing = required_expected - files.keys()
        extra = files.keys() - allowed_expected
        if missing or extra:
            raise ValueError(
                f"发布产物不匹配，缺少 {sorted(missing)}，"
                f"多出 {sorted(extra)}"
            )
        names_to_verify = {name for name in files if not name.endswith(".sha256")}
        missing_checksums = {f"{name}.sha256" for name in names_to_verify} - files.keys()
        if missing_checksums:
            raise ValueError(f"发布产物不匹配，缺少 {sorted(missing_checksums)}，多出 []")

    for path in files.values():
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"无效或空的发布文件 {path.name}")
    hashes = {name: checksum(path) for name, path in files.items()}
    for name in sorted(names_to_verify):
        content = files[f"{name}.sha256"].read_text(encoding="utf-8")
        if content != f"{hashes[name]}  ./{name}\n":
            raise ValueError(f"SHA-256 不匹配 {name}")
    if not effective_prerelease and MANAGERS in files:
        validate_manifests(
            files[MANAGERS],
            version.core_version,
            hashes,
            repo=repository or DEFAULT_REPO,
        )
    return hashes


def api(endpoint, *, method="GET", payload=None):
    arguments = ["gh", "api", "--method", method, endpoint]
    if payload is not None:
        arguments.extend(["--input", "-"])
    result = subprocess.run(
        arguments,
        input=json.dumps(payload) if payload is not None else None,
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    )
    return json.loads(result.stdout) if result.stdout.strip() else None


def list_all(endpoint):
    result = subprocess.run(
        ["gh", "api", "--paginate", "--slurp", f"{endpoint}?per_page=100"],
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    )
    return [item for page in json.loads(result.stdout) for item in page]


def ensure_git_tag(repository, tag, *, create_if_missing=False, target_commitish=None):
    try:
        return api(f"repos/{repository}/git/ref/tags/{tag}")
    except subprocess.CalledProcessError:
        if not create_if_missing:
            raise
        commitish = (target_commitish or os.environ.get("GITHUB_SHA") or "").strip()
        if not commitish:
            raise ValueError(f"标签 {tag} 不存在，且未提供 --target-commitish 或 GITHUB_SHA")
        if re.fullmatch(r"[0-9a-fA-F]{40}", commitish):
            sha = commitish
        else:
            sha = api(f"repos/{repository}/commits/{commitish}")["sha"]
        return api(
            f"repos/{repository}/git/refs",
            method="POST",
            payload={"ref": f"refs/tags/{tag}", "sha": sha},
        )


def publish_release(
    repository,
    tag,
    assets_directory,
    notes_path,
    *,
    ensure_tag=False,
    target_commitish=None,
    keep_existing_assets=False,
    force_prerelease=False,
    allow_partial=False,
    allow_missing_appcast=False,
):
    version = Version.from_tag(tag)
    if version is None:
        raise ValueError(f"无法识别应用版本标签 {tag}")
    hashes = validate_assets(
        version,
        assets_directory,
        repository=repository,
        allow_partial=allow_partial or keep_existing_assets,
        allow_missing_appcast=allow_missing_appcast,
        force_prerelease=force_prerelease,
    )
    assets = [assets_directory / name for name in sorted(hashes)]
    notes = notes_path.read_text(encoding="utf-8")
    if not notes.strip():
        raise ValueError("发布说明不能为空")
    endpoint = f"repos/{repository}/releases"
    is_prerelease = bool(version.prerelease) or bool(force_prerelease)

    # 标签必须来自已构建的提交（手动/分支发版可在校验后显式绑定当前 commit 创建标签）。
    ensure_git_tag(
        repository,
        tag,
        create_if_missing=ensure_tag,
        target_commitish=target_commitish,
    )
    releases = list_all(endpoint)
    matching = []
    for release in releases:
        existing = Version.from_tag(release["tag_name"])
        if existing is not None and existing.core == version.core:
            matching.append((existing, release))

    current = None
    if matching:
        newest, current = max(matching, key=lambda item: item[0].precedence)
        if newest.precedence > version.precedence:
            print(f"跳过 {tag}，已存在更高版本 {current['tag_name']}")
            return False
        # 兼容此前按完整标签分别创建的 Release，优先接续目标标签。
        current = next(
            (release for _, release in matching if release["tag_name"] == tag),
            current,
        )
        if current.get("immutable"):
            raise RuntimeError(f"Release {current['tag_name']} 已锁定，无法替换产物")

    preserve_unlisted = bool(
        keep_existing_assets and current is not None and current["tag_name"] == tag
    )

    metadata = {
        "tag_name": tag,
        "name": f"FluxDO {tag}",
        "body": notes,
        "draft": True,
        "prerelease": is_prerelease,
        "make_latest": "false",
    }
    if current is None:
        current = api(endpoint, method="POST", payload=metadata)
    else:
        current = api(f"{endpoint}/{current['id']}", method="PATCH", payload=metadata)
    release_endpoint = f"{endpoint}/{current['id']}"

    # 复用 Release ID。产物替换期间保持草稿，失败后可用同一标签重跑。
    expected = {path.name: path.stat().st_size for path in assets}
    if not preserve_unlisted:
        for asset in list_all(f"{release_endpoint}/assets"):
            if asset["name"] not in expected:
                api(f"{endpoint}/assets/{asset['id']}", method="DELETE")
    subprocess.run(
        ["gh", "release", "upload", tag, "--repo", repository, "--clobber", *map(str, assets)],
        check=True,
    )
    uploaded = list_all(f"{release_endpoint}/assets")
    uploaded_by_name = {asset["name"]: asset for asset in uploaded}
    if preserve_unlisted:
        assets_match = all(
            name in uploaded_by_name and uploaded_by_name[name]["size"] == size
            for name, size in expected.items()
        )
    else:
        assets_match = (
            len(uploaded) == len(expected)
            and {asset["name"]: asset["size"] for asset in uploaded} == expected
        )
    digest_mismatch = any(
        asset["name"] in hashes
        and asset.get("digest")
        and asset["digest"] != f"sha256:{hashes[asset['name']]}"
        for asset in uploaded
    )
    if (
        not assets_match
        or any(asset["state"] != "uploaded" for asset in uploaded)
        or digest_mismatch
    ):
        raise RuntimeError("Release 产物尚未完整上传，保留草稿供重跑")

    api(
        release_endpoint,
        method="PATCH",
        payload={
            "draft": False,
            "prerelease": is_prerelease,
            "make_latest": "false" if is_prerelease else "legacy",
        },
    )
    # 先完成新产物发布，再收拢同核心版本遗留的重复 Release。
    for _, release in matching:
        if release["id"] != current["id"]:
            api(f"{endpoint}/{release['id']}", method="DELETE")
    print(f"已发布 {tag}，Release ID 为 {current['id']}")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--print-core", action="store_true")
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY"))
    parser.add_argument("--assets", type=Path, default=Path("dist"))
    parser.add_argument("--notes", type=Path, default=Path("release_notes.md"))
    parser.add_argument("--ensure-tag", action="store_true")
    parser.add_argument("--target-commitish", default=os.environ.get("GITHUB_SHA"))
    parser.add_argument("--keep-existing-assets", action="store_true")
    parser.add_argument("--force-prerelease", action="store_true")
    parser.add_argument("--allow-partial", action="store_true")
    parser.add_argument("--allow-missing-appcast", action="store_true")
    args = parser.parse_args()
    version = Version.from_tag(args.tag)
    if version is None:
        parser.error(f"无法识别应用版本标签 {args.tag}")
    if args.print_core:
        print(version.core_version)
        return
    if not args.repo:
        parser.error("需要 --repo 或 GITHUB_REPOSITORY")
    published = publish_release(
        args.repo,
        args.tag,
        args.assets,
        args.notes,
        ensure_tag=args.ensure_tag,
        target_commitish=args.target_commitish,
        keep_existing_assets=args.keep_existing_assets,
        force_prerelease=args.force_prerelease,
        allow_partial=args.allow_partial,
        allow_missing_appcast=args.allow_missing_appcast,
    )
    if output := os.environ.get("GITHUB_OUTPUT"):
        with open(output, "a", encoding="utf-8") as destination:
            destination.write(f"published={str(published).lower()}\n")
            ipa_path = args.assets / "fluxdo-unsigned.ipa"
            if published and ipa_path.is_file():
                destination.write(f"ipa_size={ipa_path.stat().st_size}\n")


if __name__ == "__main__":
    main()
