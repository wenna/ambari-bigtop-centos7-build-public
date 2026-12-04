import os

from resource_management.libraries.script.script import Script
from resource_management.core.exceptions import Fail


class PhoenixClient(Script):
    def install(self, env):
        self.install_packages(env)
        self.configure(env)

    def configure(self, env):
        jar = "/usr/lib/phoenix/phoenix-client.jar"
        if not (os.path.isfile(jar) and os.access(jar, os.R_OK)):
            raise Fail("Phoenix client JAR is missing or unreadable: " + jar)


if __name__ == "__main__":
    PhoenixClient().execute()
