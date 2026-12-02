from resource_management.libraries.script.script import Script
from resource_management.core.resources.system import Execute


class PhoenixClient(Script):
    def install(self, env):
        self.install_packages(env)
        self.configure(env)

    def configure(self, env):
        Execute(["/usr/bin/test", "-r", "/usr/lib/phoenix/phoenix-client.jar"])


if __name__ == "__main__":
    PhoenixClient().execute()
