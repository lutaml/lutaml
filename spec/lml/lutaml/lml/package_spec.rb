# frozen_string_literal: true

require "spec_helper"
require_relative "../../lml_spec_setup"
require "digest"
require "fileutils"
require "json"
require "pathname"
require "tmpdir"

RSpec.describe "LML model packages and registries" do
  let(:repo_root) { File.expand_path("../../../..", __dir__) }

  def add_package(root, dir_name, name:, version:, namespace:, source:)
    dir = File.join(root, dir_name)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "#{name}.lml"), source)
    Lutaml::Lml::ModelPackage.pack(
      dir, name: name, version: version, namespace: namespace, force: true
    )
  end

  def write_registry(root, packages)
    root = File.expand_path(root)
    entries = packages.map do |package|
      relative = Pathname.new(package.root).relative_path_from(Pathname.new(root)).to_s
      Lutaml::Lml::PackageRegistry::PackageEntry.new(
        name: package.name, version: package.version,
        path: relative, digest: package.digest
      )
    end
    index = Lutaml::Lml::PackageRegistry::Index.new(
      lml_registry: 1, packages: entries,
    )
    File.write(File.join(root, "lml-registry.json"),
               "#{JSON.pretty_generate(index.to_hash)}\n")
    index
  end

  def ceramics_source
    <<~LML
      class Ceramic {
        attribute glaze, Glaze
      }

      enum Glaze {
        value "matte"
      }
    LML
  end

  def empty_registry(dir)
    FileUtils.mkdir_p(dir)
    index = Lutaml::Lml::PackageRegistry::Index.new(
      lml_registry: 1, packages: [],
    )
    File.write(File.join(dir, "lml-registry.json"),
               "#{JSON.pretty_generate(index.to_hash)}\n")
    dir
  end

  describe "Package" do
    it "packs a directory into a verified manifest" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "ceramics.lml"), ceramics_source)

        package = Lutaml::Lml::ModelPackage.pack(
          dir, name: "ceramics", version: "1.0.0", namespace: "ceramics"
        )
        manifest = JSON.parse(File.read(File.join(dir, "lml-package.json")))

        expect(manifest["lml_package"]).to eq(1)
        expect(manifest["name"]).to eq("ceramics")
        expect(manifest["version"]).to eq("1.0.0")
        expect(manifest["namespace"]).to eq("ceramics")
        expect(manifest["entry"]).to eq("ceramics.lml")
        expect(manifest["files"]).to eq([
                                          {
                                            "path" => "ceramics.lml",
                                            "sha256" => "sha256:#{Digest::SHA256.file(File.join(dir, 'ceramics.lml')).hexdigest}",
                                          },
                                        ])
        expect(manifest["digest"]).to eq(Lutaml::Lml::ModelPackage.digest_for(package.files))
        expect(package.source).to eq(ceramics_source)
        expect(Lutaml::Lml::ModelPackage.load(dir).digest).to eq(package.digest)
      end
    end

    it "refuses to overwrite a manifest without force" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "ceramics.lml"), ceramics_source)
        Lutaml::Lml::ModelPackage.pack(
          dir, name: "ceramics", version: "1.0.0", namespace: "ceramics"
        )

        expect do
          Lutaml::Lml::ModelPackage.pack(
            dir, name: "ceramics", version: "1.0.0", namespace: "ceramics"
          )
        end.to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
          expect(error.code).to eq(:already_exists)
        }
      end
    end

    it "requires an explicit entry when a package has several files" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.lml"), "class A { }\n")
        File.write(File.join(dir, "b.lml"), "class B { }\n")

        expect do
          Lutaml::Lml::ModelPackage.pack(
            dir, name: "ab", version: "1.0.0", namespace: "ab"
          )
        end.to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
          expect(error.code).to eq(:invalid_manifest)
          expect(error.message).to include("--entry")
        }

        package = Lutaml::Lml::ModelPackage.pack(
          dir, name: "ab", version: "1.0.0", namespace: "ab", entry: "b.lml", force: true
        )
        expect(package.entry).to eq("b.lml")
        expect(package.file_paths).to eq(%w[a.lml b.lml])
      end
    end

    it "refuses a tampered file, manifest digest, and registry pin" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "ceramics.lml"), ceramics_source)
        package = Lutaml::Lml::ModelPackage.pack(
          dir, name: "ceramics", version: "1.0.0", namespace: "ceramics"
        )
        path = File.join(dir, "ceramics.lml")

        expect(Lutaml::Lml::ModelPackage.load(dir, expected_digest: package.digest).digest)
          .to eq(package.digest)
        expect do
          Lutaml::Lml::ModelPackage.load(dir, expected_digest: "sha256:#{'0' * 64}")
        end.to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
          expect(error.code).to eq(:checksum_mismatch)
          expect(error.message).to include("registry pins")
        }

        File.write(path, "#{ceramics_source}\n// tampered\n")
        expect { Lutaml::Lml::ModelPackage.load(dir) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:checksum_mismatch)
            expect(error.message).to include("ceramics.lml")
          }

        File.write(path, ceramics_source)
        manifest_path = File.join(dir, "lml-package.json")
        manifest = JSON.parse(File.read(manifest_path))
        manifest["digest"] = "sha256:#{'f' * 64}"
        File.write(manifest_path, JSON.pretty_generate(manifest))
        expect { Lutaml::Lml::ModelPackage.load(dir) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:checksum_mismatch)
          }
      end
    end

    it "refuses unsafe paths, missing files, and bad manifest fields" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "ceramics.lml"), ceramics_source)
        package = Lutaml::Lml::ModelPackage.pack(
          dir, name: "ceramics", version: "1.0.0", namespace: "ceramics"
        )
        manifest_path = File.join(dir, "lml-package.json")
        original = JSON.parse(File.read(manifest_path))

        unsafe = original.merge(
          "files" => [{ "path" => "../outside.lml", "sha256" => package.files.first.sha256 }],
        )
        File.write(manifest_path, JSON.pretty_generate(unsafe))
        expect { Lutaml::Lml::ModelPackage.load(dir) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:unsafe_path)
          }

        File.write(manifest_path, JSON.pretty_generate(original))
        File.delete(File.join(dir, "ceramics.lml"))
        expect { Lutaml::Lml::ModelPackage.load(dir) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:missing_file)
          }

        File.write(manifest_path, JSON.pretty_generate(original.merge("lml_package" => 2)))
        expect { Lutaml::Lml::ModelPackage.load(dir) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:unsupported_version)
          }

        File.write(manifest_path, JSON.pretty_generate(original.merge("version" => "1.0")))
        expect { Lutaml::Lml::ModelPackage.load(dir) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:invalid_manifest)
          }

        File.write(manifest_path, "{not json")
        expect { Lutaml::Lml::ModelPackage.load(dir) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:invalid_manifest)
          }
      end

      expect { Lutaml::Lml::ModelPackage.load("/nonexistent/lml-package") }
        .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
          expect(error.code).to eq(:missing_package)
        }
    end
  end

  describe "PackageRegistry" do
    it "loads pinned packages and resolves version requirements" do
      Dir.mktmpdir do |root|
        one_zero = add_package(
          root, "ceramics-1.0.0", name: "ceramics", version: "1.0.0",
                                  namespace: "ceramics", source: ceramics_source
        )
        one_one = add_package(
          root, "ceramics-1.1.0", name: "ceramics", version: "1.1.0",
                                  namespace: "ceramics", source: ceramics_source
        )
        one_ten = add_package(
          root, "ceramics-1.10.0", name: "ceramics", version: "1.10.0",
                                   namespace: "ceramics", source: ceramics_source
        )
        write_registry(root, [one_zero, one_one, one_ten])

        registry = Lutaml::Lml::PackageRegistry.load(root)

        expect(registry.names).to eq(["ceramics"])
        expect(registry.resolve("ceramics").version).to eq("1.10.0")
        expect(registry.resolve("ceramics@1.0.0").version).to eq("1.0.0")
        expect(registry.resolve("ceramics ~> 1.0").version).to eq("1.10.0")
        expect(registry.resolve("ceramics < 1.1.0").version).to eq("1.0.0")
        expect(registry.resolve("ceramics = 1.1.0").version).to eq("1.1.0")
      end
    end

    it "reports unknown, unsatisfiable, and malformed requirements" do
      Dir.mktmpdir do |root|
        package = add_package(
          root, "ceramics-1.0.0", name: "ceramics", version: "1.0.0",
                                  namespace: "ceramics", source: ceramics_source
        )
        write_registry(root, [package])
        registry = Lutaml::Lml::PackageRegistry.load(root)

        expect { registry.resolve("missing") }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:unknown_package)
            expect(error.message).to include("ceramics")
          }
        expect { registry.resolve("ceramics >= 2.0.0") }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:unresolvable_requirement)
            expect(error.message).to include("1.0.0")
          }
        expect { registry.resolve("ceramics ~> nope") }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:invalid_requirement)
          }
      end
    end

    it "refuses a registry entry whose digest or identity does not match" do
      Dir.mktmpdir do |root|
        package = add_package(
          root, "ceramics-1.0.0", name: "ceramics", version: "1.0.0",
                                  namespace: "ceramics", source: ceramics_source
        )

        wrong_digest = Lutaml::Lml::PackageRegistry::Index.new(
          lml_registry: 1,
          packages: [
            Lutaml::Lml::PackageRegistry::PackageEntry.new(
              name: "ceramics", version: "1.0.0", path: "ceramics-1.0.0",
              digest: "sha256:#{'a' * 64}"
            ),
          ],
        )
        File.write(File.join(root, "lml-registry.json"),
                   "#{JSON.pretty_generate(wrong_digest.to_hash)}\n")
        expect { Lutaml::Lml::PackageRegistry.load(root) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:checksum_mismatch)
          }

        wrong_version = Lutaml::Lml::PackageRegistry::Index.new(
          lml_registry: 1,
          packages: [
            Lutaml::Lml::PackageRegistry::PackageEntry.new(
              name: "ceramics", version: "2.0.0", path: "ceramics-1.0.0",
              digest: package.digest
            ),
          ],
        )
        File.write(File.join(root, "lml-registry.json"),
                   "#{JSON.pretty_generate(wrong_version.to_hash)}\n")
        expect { Lutaml::Lml::PackageRegistry.load(root) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:checksum_mismatch)
            expect(error.message).to include("ceramics@2.0.0")
          }

        duplicate = Lutaml::Lml::PackageRegistry::Index.new(
          lml_registry: 1,
          packages: [
            Lutaml::Lml::PackageRegistry::PackageEntry.new(
              name: "ceramics", version: "1.0.0", path: "ceramics-1.0.0",
              digest: package.digest
            ),
            Lutaml::Lml::PackageRegistry::PackageEntry.new(
              name: "ceramics", version: "1.0.0", path: "ceramics-1.0.0",
              digest: package.digest
            ),
          ],
        )
        File.write(File.join(root, "lml-registry.json"),
                   "#{JSON.pretty_generate(duplicate.to_hash)}\n")
        expect { Lutaml::Lml::PackageRegistry.load(root) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:duplicate_package)
          }
      end
    end

    it "refuses unsafe registry paths and unsupported indexes" do
      Dir.mktmpdir do |root|
        index = Lutaml::Lml::PackageRegistry::Index.new(
          lml_registry: 1,
          packages: [
            Lutaml::Lml::PackageRegistry::PackageEntry.new(
              name: "ceramics", version: "1.0.0", path: "../escape",
              digest: "sha256:#{'a' * 64}"
            ),
          ],
        )
        File.write(File.join(root, "lml-registry.json"),
                   "#{JSON.pretty_generate(index.to_hash)}\n")
        expect { Lutaml::Lml::PackageRegistry.load(root) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:unsafe_path)
          }

        File.write(File.join(root, "lml-registry.json"),
                   "#{JSON.pretty_generate(index.to_hash.merge('lml_registry' => 2))}\n")
        expect { Lutaml::Lml::PackageRegistry.load(root) }
          .to raise_error(Lutaml::Lml::ModelPackage::Error) { |error|
            expect(error.code).to eq(:unsupported_version)
          }
      end
    end
  end

  describe "PackageResolver" do
    it "resolves a package requirement, validates the digest, and splices declarations" do
      Dir.mktmpdir do |root|
        package = add_package(
          root, "ceramics-1.0.0", name: "ceramics", version: "1.0.0",
                                  namespace: "ceramics", source: ceramics_source
        )
        write_registry(root, [package])
        source = <<~LML
          require "ceramics ~> 1.0"

          class Studio {
            attribute featured, Ceramic
          }
        LML

        resolution = Lutaml::Lml.resolve_packages(source, registry: root)

        expect(resolution.packages.map { |item| [item.name, item.version, item.digest] })
          .to eq([["ceramics", "1.0.0", package.digest]])
        expect(resolution.document.requires).to eq([])
        expect(resolution.document.classes.map(&:name)).to contain_exactly("Studio", "Ceramic")
        expect(resolution.document.enums.map(&:name)).to eq(["Glaze"])
      end
    end

    it "selects the version named by the requirement" do
      Dir.mktmpdir do |root|
        one = add_package(
          root, "ceramics-1.0.0", name: "ceramics", version: "1.0.0",
                                  namespace: "ceramics", source: ceramics_source
        )
        two = add_package(
          root, "ceramics-1.1.0", name: "ceramics", version: "1.1.0",
                                  namespace: "ceramics", source: ceramics_source
        )
        write_registry(root, [one, two])
        registry = Lutaml::Lml::PackageRegistry.load(root)

        resolution = Lutaml::Lml.resolve_packages(
          "require \"ceramics@1.0.0\"\nclass Studio { }\n", registry: registry
        )

        expect(resolution.packages.map(&:version)).to eq(["1.0.0"])
      end
    end

    it "resolves local file requirements relative to the document" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "local.lml"), "class Local { }\n")
        main = File.join(dir, "main.lml")
        source = "require \"local.lml\"\nclass Consumer { }\n"

        resolution = Lutaml::Lml.resolve_packages(
          source, registry: empty_registry(File.join(dir, "registry")), path: main
        )

        expect(resolution.packages).to eq([])
        expect(resolution.document.classes.map(&:name)).to contain_exactly("Local", "Consumer")
        expect(resolution.document.requires).to eq([])
      end
    end

    it "refuses a namespace conflict between two resolved packages" do
      Dir.mktmpdir do |root|
        first = add_package(
          root, "ceramics-1.0.0", name: "ceramics", version: "1.0.0",
                                  namespace: "shared", source: "class Ceramic { }\n"
        )
        second = add_package(
          root, "pottery-1.0.0", name: "pottery", version: "1.0.0",
                                 namespace: "shared", source: "class Pottery { }\n"
        )
        write_registry(root, [first, second])

        expect do
          Lutaml::Lml.resolve_packages(
            "require \"ceramics\"\nrequire \"pottery\"\n", registry: root
          )
        end.to raise_error(Lutaml::Lml::PackageResolver::Error) { |error|
          expect(error.code).to eq(:namespace_conflict)
          expect(error.message).to include("shared")
        }
      end
    end

    it "refuses a declaration collision in the flat namespace" do
      Dir.mktmpdir do |root|
        package = add_package(
          root, "ceramics-1.0.0", name: "ceramics", version: "1.0.0",
                                  namespace: "ceramics", source: "class Ceramic { }\n"
        )
        write_registry(root, [package])
        source = "require \"ceramics\"\nclass Ceramic { }\n"

        expect { Lutaml::Lml.resolve_packages(source, registry: root) }
          .to raise_error(Lutaml::Lml::PackageResolver::Error) { |error|
            expect(error.message).to include('duplicate declaration "Ceramic"')
            expect(error.message).to include("ceramics@1.0.0")
          }
      end
    end

    it "detects circular package and local requirements" do
      Dir.mktmpdir do |root|
        first = add_package(
          root, "alpha-1.0.0", name: "alpha", version: "1.0.0",
                               namespace: "alpha", source: "require \"beta\"\nclass Alpha { }\n"
        )
        second = add_package(
          root, "beta-1.0.0", name: "beta", version: "1.0.0",
                              namespace: "beta", source: "require \"alpha\"\nclass Beta { }\n"
        )
        write_registry(root, [first, second])

        expect { Lutaml::Lml.resolve_packages("require \"alpha\"\n", registry: root) }
          .to raise_error(Lutaml::Lml::PackageResolver::Error) { |error|
            expect(error.code).to eq(:circular_require)
          }
      end

      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.lml"), "require \"b.lml\"\nclass A { }\n")
        File.write(File.join(dir, "b.lml"), "require \"a.lml\"\nclass B { }\n")
        main = File.join(dir, "main.lml")

        expect do
          Lutaml::Lml.resolve_packages(
            "require \"a.lml\"\n", registry: empty_registry(File.join(dir, "registry")),
                                   path: main
          )
        end.to raise_error(Lutaml::Lml::PackageResolver::Error) { |error|
          expect(error.code).to eq(:circular_require)
        }
      end
    end

    it "rejects a missing local requirement" do
      Dir.mktmpdir do |dir|
        main = File.join(dir, "main.lml")

        expect do
          Lutaml::Lml.resolve_packages(
            "require \"missing.lml\"\n",
            registry: empty_registry(File.join(dir, "registry")), path: main,
          )
        end.to raise_error(Lutaml::Lml::PackageResolver::Error) { |error|
          expect(error.code).to eq(:missing_require)
          expect(error.message).to include("missing.lml")
        }
      end
    end
  end

  describe "published example" do
    it "verifies and resolves examples/lml-packages" do
      example = File.join(repo_root, "examples", "lml-packages")
      registry = Lutaml::Lml::PackageRegistry.load(example)

      expect(registry.packages.map { |package| [package.name, package.version, package.namespace] })
        .to eq([["ceramics", "1.0.0", "ceramics"]])

      source = File.read(File.join(example, "consumer.lml"))
      resolution = Lutaml::Lml.resolve_packages(source, registry: registry)

      expect(resolution.packages.map(&:name)).to eq(["ceramics"])
      expect(resolution.document.namespaces.map(&:name)).to eq(["ceramics"])
      expect(resolution.document.classes.map(&:name)).to contain_exactly("Studio", "Ceramic")
      expect(resolution.document.enums.map(&:name)).to eq(["Glaze"])
      expect(Lutaml::Lml.format(resolution.document)).to include("class Studio")
    end
  end
end
