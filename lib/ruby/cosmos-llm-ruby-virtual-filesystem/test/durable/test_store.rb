# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

module Cosmos
  module Llm
    module VirtualFilesystem
      class TestTreeEdits < Minitest::Test
        def setup
          @fs = Filesystem.new('project') do
            file 'README.md', content: '# hi', kind: 'doc'
            directory('src') { file 'main.rb', content: 'puts 1' }
          end
        end

        def test_relative_files_round_trip_through_find_file
          paths = @fs.relative_files.map { |entry| entry[:path] }

          assert_equal %w[README.md src/main.rb], paths
          paths.each { |path| refute_nil @fs.find_file(path) }
        end

        def test_with_file_leaves_the_receiver_unchanged
          updated = @fs.with_file('src/lib/new.rb', 'x')

          assert_nil @fs.find_file('src/lib/new.rb')
          assert_equal 'x', updated.find_file('src/lib/new.rb').content
          assert_equal 'puts 1', updated.find_file('src/main.rb').content
        end

        def test_with_file_replaces_and_keeps_attributes
          updated = @fs.with_file('README.md', '# new')

          assert_equal '# new', updated.find_file('README.md').content
          assert_equal({ kind: 'doc' }, updated.find_file('README.md').attributes)
          assert_equal 1, updated.files.size
        end

        def test_without_file
          updated = @fs.without_file('src/main.rb')

          assert_nil updated.find_file('src/main.rb')
          refute_nil @fs.find_file('src/main.rb')
          assert_same @fs, @fs.without_file('missing.txt')
        end

        def test_deep_copy_is_isolated_from_later_dsl_calls
          copy = @fs.deep_copy
          @fs.children.first.file('late.rb')

          assert_nil copy.find_file('src/late.rb')
          assert_equal @fs.find_file('src/main.rb'), copy.find_file('src/main.rb')
        end
      end

      class TestStorePaths < Minitest::Test
        def test_normalize_path
          assert_equal 'a/b.txt', Store.normalize_path('/a/./b.txt')
          assert_equal 'b.txt', Store.normalize_path('a/../b.txt')
          assert_equal 'a/b', Store.normalize_path('a//b/')
        end

        def test_normalize_path_rejects_escapes_and_empty_paths
          ['../x', 'a/../../x', '', '/', "a\x00b"].each do |path|
            assert_raises(InvalidPathError, path.inspect) { Store.normalize_path(path) }
          end
          assert_raises(InvalidPathError) { Store.normalize_path(nil) }
        end

        def test_digest_of
          assert_equal Store.digest_of('abc'), Store.digest_of(+'abc')
          refute_equal Store.digest_of('abc'), Store.digest_of('abd')
          assert_match(/\Asha256:\h{64}\z/, Store.digest_of(nil))
        end

        def test_coerce
          store = Store::Memory.new

          assert_same store, Store.coerce(store)
          assert_kind_of Store::Memory, Store.coerce(Filesystem.new('/'))
          Dir.mktmpdir { |dir| assert_kind_of Store::Directory, Store.coerce(dir) }
        end
      end

      class TestMemoryStore < Minitest::Test
        def setup
          @fs = Filesystem.new('/') { file 'a.txt', content: 'one' }
          @store = Store::Memory.new(@fs)
        end

        def test_write_updates_the_store_not_the_original_tree
          @store.write('a.txt', 'two')
          @store.write('dir/b.txt', 'three')

          assert_equal 'two', @store.read('a.txt')
          assert_equal %w[a.txt dir/b.txt], @store.list
          assert_equal 'one', @fs.find_file('a.txt').content
        end

        def test_snapshots_do_not_change
          before = @store.filesystem
          @store.write('a.txt', 'two')

          assert_equal 'one', before.find_file('a.txt').content
        end

        def test_read_missing_raises
          assert_raises(FileNotFoundError) { @store.read('missing.txt') }
          assert_nil @store.find('missing.txt')
          refute @store.exist?('missing.txt')
        end

        def test_digest_tracks_content
          first = @store.digest('a.txt')
          @store.write('a.txt', 'one')

          assert_equal first, @store.digest('a.txt')
          @store.write('a.txt', 'two')
          refute_equal first, @store.digest('a.txt')
          assert_nil @store.digest('missing.txt')
        end

        def test_delete
          assert @store.delete('a.txt')
          refute @store.delete('a.txt')
          assert_empty @store.list
        end

        def test_write_all_is_all_or_nothing
          assert_raises(InvalidPathError) { @store.write_all('a.txt' => 'changed', '../escape' => 'x') }
          assert_equal 'one', @store.read('a.txt')

          @store.write_all('a.txt' => 'changed', 'b.txt' => 'new')
          assert_equal %w[changed new], [@store.read('a.txt'), @store.read('b.txt')]
        end
      end

      class TestDirectoryStore < Minitest::Test
        def setup
          @dir = Dir.mktmpdir
          File.write(File.join(@dir, 'a.txt'), 'one')
          FileUtils.mkdir_p(File.join(@dir, '.git'))
          File.write(File.join(@dir, '.git', 'HEAD'), 'ref')
          @store = Store::Directory.new(@dir)
        end

        def teardown
          FileUtils.remove_entry(@dir)
        end

        def test_read_write_list_delete
          @store.write('src/b.rb', 'puts 2')

          assert_equal %w[a.txt src/b.rb], @store.list
          assert_equal 'puts 2', File.read(File.join(@dir, 'src', 'b.rb'))
          assert_equal 'one', @store.read('a.txt')
          assert @store.delete('src/b.rb')
          refute File.exist?(File.join(@dir, 'src', 'b.rb'))
        end

        def test_rejects_paths_outside_the_root
          assert_raises(InvalidPathError) { @store.read('../outside') }
          assert_raises(InvalidPathError) { @store.write('/../../etc/passwd', 'x') }
        end

        def test_does_not_follow_symlinks
          File.symlink('/etc', File.join(@dir, 'etc'))
          File.symlink(File.join(@dir, 'a.txt'), File.join(@dir, 'link.txt'))

          assert_raises(InvalidPathError) { @store.read('etc/hostname') }
          assert_raises(InvalidPathError) { @store.write('link.txt', 'x') }
          assert_equal %w[a.txt], @store.list
          assert_equal 'one', File.read(File.join(@dir, 'a.txt'))
        end

        def test_hidden_paths
          assert_raises(InvalidPathError) { @store.read('.git/HEAD') }
          assert_equal 'ref', Store::Directory.new(@dir, hidden: true).read('.git/HEAD')
        end

        def test_write_keeps_permissions_and_leaves_no_temp_files
          path = File.join(@dir, 'a.txt')
          File.chmod(0o640, path)
          @store.write('a.txt', 'two')

          assert_equal 0o640, File.stat(path).mode & 0o777
          assert_equal %w[.git a.txt], Dir.children(@dir).sort
        end

        def test_binary_content_and_digest
          File.binwrite(File.join(@dir, 'bin.dat'), "\xFF\x00".b)

          assert_equal Encoding::BINARY, @store.read('bin.dat').encoding
          assert_equal Encoding::UTF_8, @store.read('a.txt').encoding
          assert_equal Store.digest_of('one'), @store.digest('a.txt')
        end

        def test_write_all_rolls_back
          failing = Class.new(Store::Directory) do
            def write(path, content)
              raise IOError, 'disk full' if path == 'b.txt'

              super
            end
          end.new(@dir)

          assert_raises(IOError) { failing.write_all('a.txt' => 'changed', 'b.txt' => 'new') }
          assert_equal 'one', @store.read('a.txt')
          refute @store.exist?('b.txt')
        end
      end
    end
  end
end
