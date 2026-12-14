Name: ranger_3_3_0-jackson
Version: 1.9.13
Release: 1.el7
Summary: Jackson 1 provider for the isolated BIGTOP Ranger 2.4 plugin loaders
License: Apache-2.0
BuildArch: noarch
AutoReqProv: no

%description
Jackson JAX-RS provider and dependencies used by the Ranger policy client.
These jars are private to the plugins and do not replace Hadoop's Jackson 2.

%install
base=%{buildroot}/usr/bigtop/3.3.0/usr/lib
for plugin in hdfs yarn hive hbase; do
    case "$plugin" in
        hdfs|yarn) service=hadoop ;;
        *) service=$plugin ;;
    esac
    for parent in "$service" "ranger-$plugin-plugin"; do
        dest="$base/$parent/lib/ranger-$plugin-plugin-impl"
        mkdir -p "$dest"
        for jar in %{_sourcedir}/jackson-*-%{version}.jar; do
            # The HBase RPM already owns the provider in both directories.
            if [ "$plugin" = hbase ] && [ "$(basename "$jar")" = jackson-jaxrs-%{version}.jar ]; then
                continue
            fi
            install -m 0644 "$jar" "$dest/"
        done
    done
done

%files
/usr/bigtop/3.3.0/usr/lib/*/lib/ranger-*-plugin-impl/jackson-*.jar
