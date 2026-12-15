"""Entry point used by the app: python -I run_engine.py --workdir DIR --role ROLE"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

if __name__ == "__main__":
    from spektrafilm_engine.server import main

    main()
