#!/usr/bin/env python3
"""
Legacy entrypoint — delegates to build_packages.py which generates:
  - build/pakdm-extension-v<ver>.zip
  - build/pakdm-extension-chrome-store-v<ver>.zip
  - build/pakdm-firefox-v<ver>.zip (+ build/pakdm-extension-firefox.zip alias)
"""
from build_packages import main

if __name__ == "__main__":
    main()
