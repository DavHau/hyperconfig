# The prompt page's unit tests (./test_prompt_page.py) on hermes' python.
{
  pkgs,
  hermesPackage,
}:
pkgs.runCommand "prompt-page-test" { } ''
  cp ${./prompt_page.py} prompt_page.py
  cp ${./test_prompt_page.py} test_prompt_page.py
  export HOME=/nonexistent PYTHONDONTWRITEBYTECODE=1
  ${hermesPackage.hermesVenv}/bin/python3 -m unittest -v test_prompt_page
  touch $out
''
