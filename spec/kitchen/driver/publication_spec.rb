# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Kitchen::Driver::Digitalocean, "#publish" do
  let(:verification) { "a122c478-b3d3-48f2-b4d0-7581e38c7364" }
  let(:options) { { kitchen_root: @root, sealed_verification_id: verification, server_wait_timeout: 0 } }
  let(:driver) { build_driver(options) }
  let(:state) do
    stub_droplet_create
    stub_droplet_find
    created = {}
    build_driver.create(created)
    created.merge(last_action: "verify", last_action_id: verification)
  end
  let(:source) { droplet_payload(status: "off", volume_ids: []) }
  let(:name) { "kitchen-1234-#{verification}" }
  let(:action) { { id: 56, type: "snapshot", resource_type: "droplet", resource_id: 1234, status: "completed" } }
  let(:snapshot) { { id: "789", name: name, resource_type: "droplet", resource_id: "1234", regions: ["nyc1"] } }
  let(:image) { { id: 789, name: name, type: "snapshot", public: false, regions: ["nyc1"], status: "available" } }
  let(:api) { "#{DigitalOceanAPI::API_ROOT}/v2" }
  let(:actions) { "#{api}/droplets/1234/actions" }

  around do |example|
    Dir.mktmpdir do |dir|
      @root = dir
      example.run
    end
  end

  before { state }

  def response(body, status = 200)
    { status: status, body: body.to_json, headers: DigitalOceanAPI::JSON_HEADERS }
  end

  def stub_publication
    stub_droplet_find(droplets: [source, source.merge(snapshot_ids: [789])])
    stub_request(:post, actions).with(body: { type: "snapshot", name: name })
      .to_return(response({ action: action.merge(status: "in-progress") }, 201))
    stub_request(:get, "#{actions}/56").to_return(response(action: action))
    stub_request(:get, "#{api}/snapshots/789").to_return(response(snapshot: snapshot))
    stub_request(:get, "#{api}/images/789").to_return(response(image: image))
  end

  it "publishes once, survives source deletion and supplies the exact create selector" do
    stub_publication
    original = state.dup
    id = driver.publish(state)
    expect(id).to eq(789)
    expect(state).to eq(original)
    expect(log_output).to include("789", "1234", "nyc1", "56")
    expect(build_driver(options).publish(state)).to eq(id)
    expect(WebMock).to have_requested(:post, actions).once
    expect(WebMock).not_to have_requested(:delete, /./)

    stub_droplet_delete
    driver.destroy(state)
    expect(state).not_to have_key(:digitalocean_source)
    expect(WebMock).not_to have_requested(:delete, /snapshots|images/)
    stub_droplet_create(droplet: droplet_payload(id: 4321))
    stub_droplet_find(id: 4321, droplets: [droplet_payload(id: 4321)])
    build_driver(image: id).create({})
    expect(WebMock).to have_requested(:post, "#{api}/droplets").with(body: hash_including(image: 789))
  end

  let(:receipt) { File.join(@root, ".kitchen", "digitalocean", "1234.json") }

  it "requires a seal for this exact successful verification before any lookup" do
    [nil, true, "yes", "a-different-verification"].each do |seal|
      expect { build_driver(options.merge(sealed_verification_id: seal)).publish(state) }
        .to raise_error(Kitchen::ActionFailed, /sealed_verification_id/)
    end
    [{ last_action: "create" }, { last_error: "failed" }, { verification_in_progress: true },
     { publication_cleanup_pending: true }, { last_action_id: nil }].each do |change|
      expect { driver.publish(state.merge(change)) }.to raise_error(Kitchen::ActionFailed, /Verify/)
    end
    expect(WebMock).to have_requested(:get, "#{api}/droplets/1234").once # create only
  end

  it "never backfills ownership by reusing an existing server" do
    legacy = state.except(:digitalocean_source)
    driver.create(legacy)
    expect { driver.publish(legacy) }.to raise_error(Kitchen::ActionFailed, /Recreate/)
    expect { driver.publish(state.merge(server_id: "../other")) }.to raise_error(Kitchen::ActionFailed, /Recreate/)
  end

  it "rejects a different Kitchen instance, region or connection target" do
    stub_droplet_find(droplets: [source])
    other = build_driver(options, kitchen_instance(name: "another"))
    expect { other.publish(state) }.to raise_error(Kitchen::ActionFailed, /identity/)
    expect { build_driver(options.merge(region: "lon1")).publish(state) }.to raise_error(Kitchen::ActionFailed, /identity/)
    expect { driver.publish(state.merge(hostname: "192.0.2.9")) }.to raise_error(Kitchen::ActionFailed, /identity/)
  end

  {
    "wrong ID" => { id: 987 },
    "renamed" => { name: "another" },
    "replaced" => { created_at: "2026-01-03T00:00:00Z" },
    "rebuilt" => { image: { id: 9, distribution: "Ubuntu" } },
    "running" => { status: "active" },
    "locked" => { locked: true },
    "non-Linux" => { image: { id: 155_500_000, distribution: "FreeBSD" } },
    "unknown OS" => { image: { id: 155_500_000, distribution: "Unknown" } },
    "attached storage" => { volume_ids: ["volume"] },
    "unknown storage" => { volume_ids: nil },
    "unknown snapshot inventory" => { snapshot_ids: nil },
    "existing snapshot" => { snapshot_ids: [789] },
  }.each do |reason, change|
    it "rejects an unsafe source before submission (#{reason})" do
      stub_droplet_find(droplets: [source.merge(change)])
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed)
      expect(WebMock).not_to have_requested(:post, actions)
      expect(File.exist?(receipt)).to be(false)
    end
  end

  it "waits through action progress, snapshot propagation and regional image readiness" do
    stub_publication
    stub_droplet_find(droplets: [source, source, source.merge(snapshot_ids: [789])])
    stub_request(:get, "#{actions}/56").to_return(response(action: action.merge(status: "in-progress")),
                                                 response(action: action))
    stub_request(:get, "#{api}/snapshots/789").to_return(response({}, 404), response(snapshot: snapshot))
    stub_request(:get, "#{api}/images/789").to_return(
      response({}, 404), response(image: image.merge(status: "pending")),
      response(image: image.merge(regions: [])), response(image: image)
    )
    expect(build_driver(options.merge(server_wait_timeout: 3)).publish(state)).to eq(789)
    expect(WebMock).to have_requested(:get, "#{api}/images/789").times(4)
    expect(JSON.parse(File.read(receipt))).to include("droplet_id" => 1234, "action_id" => 56,
      "name" => name, "snapshot_id" => 789, "region" => "nyc1", "ready_at" => a_kind_of(String))
    expect(File.stat(receipt).mode & 0o777).to eq(0o600)
  end

  it "does not submit without a durable local reservation" do
    stub_droplet_find(droplets: [source])
    File.write(File.join(@root, ".kitchen"), "file")
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /receipt/)
    expect(WebMock).not_to have_requested(:post, actions)
  end

  it "stops on a damaged receipt instead of starting over" do
    stub_publication
    driver.publish(state)
    File.write(receipt, JSON.parse(File.read(receipt)).except("snapshot_id").to_json)
    expect { build_driver(options).publish(state) }.to raise_error(Kitchen::ActionFailed, /conflicting/)
    File.write(receipt, "{")
    expect { build_driver(options).publish(state) }.to raise_error(Kitchen::ActionFailed, /receipt/)
    expect(WebMock).to have_requested(:post, actions).once
  end

  it "rejects a source that changes during the action" do
    stub_publication
    stub_droplet_find(droplets: [source, source.merge(status: "active", snapshot_ids: [789])])
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /stopped/)
    expect(WebMock).not_to have_requested(:get, "#{api}/images/789")
  end

  it "does not mistake a denied snapshot read for propagation" do
    stub_publication
    stub_request(:get, "#{api}/snapshots/789").to_return(response({}, 403))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /receipt/)
    expect(WebMock).not_to have_requested(:get, "#{api}/images/789")
  end

  it "prevents replay after an uncertain POST and hides response details" do
    stub_droplet_find(droplets: [source])
    stub_request(:post, actions).to_return(response({ message: "token-abcd private-data" }, 500))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /receipt/) do |error|
      expect(error.cause).to be_nil
      expect([error.message, log_output, File.read(receipt)].join).not_to match(/token-abcd|private-data/)
    end
    expect { build_driver(options).publish(state) }.to raise_error(Kitchen::ActionFailed, /Unconfirmed/)
    expect(WebMock).to have_requested(:post, actions).once
  end

  it "rejects a mismatched action at submission" do
    stub_droplet_find(droplets: [source])
    stub_request(:post, actions).to_return(response({ action: action.merge(resource_id: 99) }, 201))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Unexpected/)
    expect(WebMock).not_to have_requested(:get, "#{actions}/56")
  end

  [{ id: 99 }, { resource_id: 23 }, { resource_type: "volume" }, { type: "shutdown" },
   { status: "errored" }, { status: "unknown" }].each do |change|
    it "refuses a failed or unrelated action #{change}" do
      stub_publication
      stub_request(:get, "#{actions}/56").to_return(response(action: action.merge(change)))
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /snapshot action/)
      expect(WebMock).not_to have_requested(:get, "#{api}/images/789")
    end
  end

  it "resumes the exact action after timeout without trusting a different verification" do
    stub_publication
    stub_request(:get, "#{actions}/56").to_return(response(action: action.merge(status: "in-progress")),
                                                 response(action: action))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Timed out.*56/)
    other = verification.sub("a122", "b122")
    expect { build_driver(options.merge(sealed_verification_id: other)).publish(state.merge(last_action_id: other)) }
      .to raise_error(Kitchen::ActionFailed, /conflicting/)
    expect(build_driver(options).publish(state)).to eq(789)
    expect(WebMock).to have_requested(:post, actions).once
  end

  it "rejects competing snapshot IDs even after the action succeeds" do
    stub_publication
    stub_droplet_find(droplets: [source, source.merge(snapshot_ids: [789, 790])])
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Ambiguous/)
  end

  it "pins the first confirmed snapshot while waiting for the image" do
    stub_publication
    stub_request(:get, "#{api}/images/789").to_return(response(image: image.merge(status: "pending")))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Timed out/)
    stub_droplet_find(droplets: [source.merge(snapshot_ids: [790])])
    expect { build_driver(options).publish(state) }.to raise_error(Kitchen::ActionFailed, /changed/)
    expect(WebMock).to have_requested(:post, actions).once
  end

  [{ resource_type: "volume" }, { resource_id: "99" }, { name: "collision" }, { id: "55" }].each do |change|
    it "rejects a snapshot with mismatched provenance #{change}" do
      stub_publication
      stub_request(:get, "#{api}/snapshots/789").to_return(response(snapshot: snapshot.merge(change)))
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /does not match/)
    end
  end

  [{ id: 99 }, { public: true }, { public: nil }, { type: "backup" }, { name: "other" },
   { status: "deleted" }, { status: nil }, { regions: ["lon1"] }].each do |change|
    it "never announces or deletes an unsuitable image #{change}" do
      stub_publication
      stub_request(:get, "#{api}/images/789").to_return(response(image: image.merge(change)))
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed)
      expect(log_output).not_to include("Published")
      expect(WebMock).not_to have_requested(:delete, /./)
    end
  end

  it "fails closed on image read errors" do
    stub_publication
    stub_request(:get, "#{api}/images/789").to_return(response({}, 403))
    expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Cannot read/)
  end
end
