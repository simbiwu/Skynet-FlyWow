from __future__ import annotations

import shutil
import tempfile
import unittest
from pathlib import Path

import check_skill_structure as checker


class SkillStructureTests(unittest.TestCase):
    def test_current_skill_structure(self) -> None:
        """复制当前三个 Skill 后检查完整结构，避免旧覆盖包夹具掩盖入口失效。"""
        package_root = Path(__file__).resolve().parents[2]  # 当前检查器所属仓库，提供真实 Skill 路由。
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)  # 测试独占工程，只在这里检查和破坏夹具。
            shutil.copytree(package_root / ".agents/skills", root / ".agents/skills")
            self.assertEqual([], checker.run_checks(root))

    def test_each_skill_rejects_missing_reference(self) -> None:
        """任一入口新增失效 reference 都应报错，包含过去没有扫描的教学入口。"""
        package_root = Path(__file__).resolve().parents[2]  # 提供当前有效的规范基线。
        for skill_relative in checker.SKILLS:
            with self.subTest(skill=skill_relative), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)  # 每个入口使用独立夹具，不继承上一次破坏。
                shutil.copytree(package_root / ".agents/skills", root / ".agents/skills")
                path = root / skill_relative  # 本用例要破坏的入口，其他入口保持有效。
                path.write_text(
                    path.read_text(encoding="utf-8") + "\n读取 `references/不存在的规则.md`。\n",
                    encoding="utf-8",
                )
                errors = checker.run_checks(root)  # 应指向当前入口及缺失目标，不能只检查错误数量。
                self.assertTrue(any(
                    skill_relative in item and "reference 路径无效：references/不存在的规则.md" in item
                    for item in errors
                ), errors)

    def test_teaching_reference_removal_is_reported(self) -> None:
        """移除真实教学正文后必须失败，防止只保留短入口却丢失课程要求。"""
        package_root = Path(__file__).resolve().parents[2]  # 提供入口和其真实引用文件。
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)  # 仅删除测试自己复制的正文，不修改真实规范。
            shutil.copytree(package_root / ".agents/skills", root / ".agents/skills")
            reference = root / ".agents/skills/source-based-practical-teaching/references/完整课程与修订.md"
            reference.unlink()  # 模拟打包或迁移时漏交付正文。
            errors = checker.run_checks(root)  # 断言实际缺失路径，而非依赖固定错误条数。
            self.assertTrue(any("reference 路径无效：references/完整课程与修订.md" in item for item in errors), errors)

    def test_frontmatter_requires_expected_name(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / ".agents/skills/example/SKILL.md"
            path.parent.mkdir(parents=True)
            path.write_text(
                "---\nname: wrong\ndescription: 中文触发说明\n---\n正文\n",
                encoding="utf-8",
            )
            original_root = checker.ROOT
            checker.ROOT = root
            try:
                errors = checker.check_skill_file(
                    ".agents/skills/example/SKILL.md", "expected"
                )
            finally:
                checker.ROOT = original_root
            self.assertTrue(any("name 必须是 expected" in item for item in errors))

    def test_frontmatter_rejects_unclosed_block(self) -> None:
        fields, problem = checker.parse_frontmatter(
            "---\nname: sample\ndescription: 中文说明\n"
        )
        self.assertIsNone(fields)
        self.assertEqual("YAML frontmatter 未闭合", problem)

    def test_reference_list_has_no_duplicate_paths(self) -> None:
        self.assertEqual(
            len(checker.REQUIRED_REFERENCES),
            len(set(checker.REQUIRED_REFERENCES)),
        )

    def test_all_three_skill_entries_are_declared(self) -> None:
        self.assertEqual(3, len(checker.SKILLS))
        self.assertIn(
            ".agents/skills/flywow-engineering-workflow/SKILL.md",
            checker.SKILLS,
        )


if __name__ == "__main__":
    unittest.main()
