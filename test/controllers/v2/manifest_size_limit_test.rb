require "test_helper"

# write-path.D3 — the manifest body and the referenced config blob are each
# capped at ManifestProcessor::MAX_DOCUMENT_SIZE (4,194,304 bytes). A body over
# the cap answers 413 MANIFEST_INVALID without buffering more than cap+1 bytes;
# a config file over the cap answers 400 MANIFEST_INVALID before it is read.
class V2::ManifestSizeLimitTest < ActionDispatch::IntegrationTest
  LIMIT = 4_194_304
  OCI_MANIFEST = "application/vnd.oci.image.manifest.v1+json".freeze

  # A rack.input that yields `total` filler bytes on demand and counts every
  # byte handed out, so a test can prove how much of the body the app read.
  class CountingInput
    attr_reader :bytes_read

    def initialize(total)
      @total = total
      @pos = 0
      @bytes_read = 0
    end

    def read(length = nil, buffer = nil)
      remaining = @total - @pos
      return (length.nil? || length.zero? ? +"" : nil) if remaining <= 0

      n = length ? [ length, remaining ].min : remaining
      @pos += n
      @bytes_read += n
      data = ("a" * n).b
      buffer ? buffer.replace(data) : data
    end

    def rewind
      @pos = 0
    end

    def gets = read(64 * 1024)
    def each = nil
    def close = nil
  end

  setup do
    @storage_dir = Dir.mktmpdir
    Rails.configuration.storage_path = @storage_dir
    @blob_store = BlobStore.new(@storage_dir)

    @repo_name = "limit-repo-#{SecureRandom.hex(3)}"
    Repository.create!(name: @repo_name, owner_identity: identities(:tonny_google))

    @config_content = File.read(Rails.root.join("test/fixtures/configs/image_config.json"))
    @config_digest = store_blob(@config_content)
    @layer_content = SecureRandom.random_bytes(1024)
    @layer_digest = store_blob(@layer_content)
  end

  teardown do
    FileUtils.rm_rf(@storage_dir)
  end

  # --- Manifest body ---

  test "a body of exactly the limit is stored byte for byte" do
    body = manifest_of_size(LIMIT)

    put_manifest(@repo_name, body)

    assert_response 201
    manifest = Manifest.find_by!(digest: response.headers["Docker-Content-Digest"])
    assert_equal LIMIT, manifest.size
    assert_equal body, manifest.payload
  end

  test "a body one byte over the limit answers 413 MANIFEST_INVALID and stores nothing" do
    assert_no_difference -> { Manifest.count } do
      put_manifest(@repo_name, manifest_of_size(LIMIT + 1))
    end

    assert_response 413
    assert_equal "MANIFEST_INVALID", error_code
  end

  test "a declared length over the limit is refused without reading the body" do
    input = CountingInput.new(LIMIT + 1)

    status, body = call_app(@repo_name, input, "CONTENT_LENGTH" => (LIMIT + 1).to_s)

    assert_equal 413, status
    assert_equal "MANIFEST_INVALID", JSON.parse(body)["errors"][0]["code"]
    assert_equal 0, input.bytes_read
  end

  test "a body without a length is read at most to the limit plus one byte" do
    input = CountingInput.new(LIMIT * 3)

    status, = call_app(@repo_name, input)

    assert_equal 413, status
    assert_operator input.bytes_read, :<=, LIMIT + 1
  end

  # A server that passes Transfer-Encoding through would otherwise let Rails'
  # parameter logging read the whole body before the action
  # (ActionDispatch::Request#content_length), so the cap must hold there too.
  test "a chunked body is read at most to the limit plus one byte" do
    input = CountingInput.new(LIMIT * 3)

    status, body = call_app(@repo_name, input, "HTTP_TRANSFER_ENCODING" => "chunked")

    assert_equal 413, status
    assert_equal "MANIFEST_INVALID", JSON.parse(body)["errors"][0]["code"]
    assert_operator input.bytes_read, :<=, LIMIT + 1
  end

  test "a chunked body of exactly the limit is stored byte for byte" do
    manifest = manifest_of_size(LIMIT)

    status, = call_app(@repo_name, StringIO.new(manifest), "HTTP_TRANSFER_ENCODING" => "chunked")

    assert_equal 201, status
    assert_equal manifest, Manifest.find_by!(digest: DigestCalculator.compute(manifest)).payload
  end

  test "an understated length does not let an oversized body through" do
    input = CountingInput.new(LIMIT * 3)

    status, = call_app(@repo_name, input, "CONTENT_LENGTH" => "100")

    assert_equal 413, status
    assert_operator input.bytes_read, :<=, LIMIT + 1
  end

  test "the media type is judged before the size" do
    input = CountingInput.new(LIMIT + 1)

    status, body = call_app(@repo_name, input, "CONTENT_TYPE" => "application/json", "CONTENT_LENGTH" => (LIMIT + 1).to_s)

    assert_equal 415, status
    assert_equal "UNSUPPORTED", JSON.parse(body)["errors"][0]["code"]
  end

  # --- Config blob ---

  test "a config file of exactly the limit is accepted" do
    digest = store_blob(config_of_size(LIMIT))

    put_manifest(@repo_name, manifest_json(config_digest: digest, config_size: LIMIT))

    assert_response 201
  end

  test "a config file one byte over the limit answers 400 naming the config blob and the limit" do
    digest = store_blob(config_of_size(LIMIT + 1))

    put_manifest(@repo_name, manifest_json(config_digest: digest, config_size: LIMIT + 1))

    assert_response 400
    assert_equal "MANIFEST_INVALID", error_code
    message = JSON.parse(response.body)["errors"][0]["message"]
    assert_includes message, "config blob"
    assert_includes message, LIMIT.to_s
  end

  test "an understated config size does not let an oversized config file through" do
    digest = store_blob(config_of_size(LIMIT + 1))

    put_manifest(@repo_name, manifest_json(config_digest: digest, config_size: 100))

    assert_response 400
    assert_equal "MANIFEST_INVALID", error_code
  end

  # --- First write to a new repository ---

  test "an oversized body on a first write leaves no repository row" do
    name = "limit-new-#{SecureRandom.hex(3)}"

    put_manifest(name, manifest_of_size(LIMIT + 1))

    assert_response 413
    assert_not Repository.exists?(name: name)
  end

  test "an oversized config on a first write leaves no repository, manifest, tag, layer or tag event row" do
    name = "limit-new-#{SecureRandom.hex(3)}"
    digest = store_blob(config_of_size(LIMIT + 1))

    assert_no_difference [ "Manifest.count", "Tag.count", "Layer.count", "TagEvent.count" ] do
      put_manifest(name, manifest_json(config_digest: digest, config_size: LIMIT + 1))
    end

    assert_response 400
    assert_not Repository.exists?(name: name)
  end

  # --- Layers are not capped ---

  test "a layer larger than the limit uploads and can be referenced by a manifest" do
    layer = SecureRandom.random_bytes(LIMIT + 1024)
    digest = DigestCalculator.compute(layer)

    post "/v2/#{@repo_name}/blobs/uploads?digest=#{digest}",
         params: layer,
         headers: { "CONTENT_TYPE" => "application/octet-stream" }.merge(basic_auth_for)
    assert_response 201

    put_manifest(@repo_name, manifest_json(layer_digest: digest, layer_size: layer.bytesize))
    assert_response 201
  end

  private

  def store_blob(content)
    digest = DigestCalculator.compute(content)
    @blob_store.put(digest, StringIO.new(content))
    digest
  end

  def manifest_json(config_digest: @config_digest, config_size: @config_content.bytesize,
                    layer_digest: @layer_digest, layer_size: @layer_content.bytesize, annotations: nil)
    document = {
      schemaVersion: 2,
      mediaType: OCI_MANIFEST,
      config: { mediaType: "application/vnd.oci.image.config.v1+json", size: config_size, digest: config_digest },
      layers: [ { mediaType: "application/vnd.oci.image.layer.v1.tar+gzip", size: layer_size, digest: layer_digest } ]
    }
    document[:annotations] = annotations if annotations
    document.to_json
  end

  # A valid OCI manifest padded through an annotation to exactly `size` bytes.
  def manifest_of_size(size)
    base = manifest_json(annotations: { "pad" => "" })
    manifest_json(annotations: { "pad" => "a" * (size - base.bytesize) }).tap { |json| assert_equal size, json.bytesize }
  end

  # A valid image config padded through a label to exactly `size` bytes.
  def config_of_size(size)
    build = ->(pad) { { architecture: "amd64", os: "linux", config: { Labels: { pad: pad } } }.to_json }
    build.call("a" * (size - build.call("").bytesize)).tap { |json| assert_equal size, json.bytesize }
  end

  def put_manifest(name, body)
    put "/v2/#{name}/manifests/v1", params: body, headers: { "CONTENT_TYPE" => OCI_MANIFEST }.merge(basic_auth_for)
  end

  def error_code
    JSON.parse(response.body)["errors"][0]["code"]
  end

  # Drives the whole middleware stack with a counting rack.input, which an
  # integration-test `put` cannot supply.
  def call_app(name, input, headers = {})
    env = Rack::MockRequest.env_for(
      "http://www.example.com/v2/#{name}/manifests/v1",
      method: "PUT", input: input,
      "CONTENT_TYPE" => OCI_MANIFEST,
      "HTTP_AUTHORIZATION" => basic_auth_for["Authorization"]
    )
    env.delete("CONTENT_LENGTH")
    env.merge!(headers)
    status, _headers, body = Rails.application.call(env)
    text = +""
    body.each { |part| text << part }
    body.close if body.respond_to?(:close)
    [ status, text ]
  end
end
