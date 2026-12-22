# frozen_string_literal: true

require_relative 'test_helper'

class GroupResizeTest < Minitest::Test
  Tool = SkRubyMcp::Tools::ResizeGroup

  class Point
    attr_reader :x, :y, :z

    def initialize(x, y, z)
      @x = x.to_f
      @y = y.to_f
      @z = z.to_f
    end

    def transform(transformation)
      transformation.apply(self)
    end
  end

  class Vector
    attr_reader :x, :y, :z

    def initialize(x, y, z)
      @x = x
      @y = y
      @z = z
    end
  end

  class Transformation
    IDENTITY = [
      [1.0, 0.0, 0.0, 0.0],
      [0.0, 1.0, 0.0, 0.0],
      [0.0, 0.0, 1.0, 0.0],
      [0.0, 0.0, 0.0, 1.0]
    ].freeze

    def initialize(matrix = IDENTITY)
      @matrix = matrix.map(&:dup)
    end

    def self.scaling(point, sx, sy, sz)
      scales = [sx.to_f, sy.to_f, sz.to_f]
      coords = [point.x, point.y, point.z]
      matrix = IDENTITY.map(&:dup)
      3.times do |index|
        matrix[index][index] = scales[index]
        matrix[index][3] = coords[index] * (1.0 - scales[index])
      end
      new(matrix)
    end

    def *(other)
      rows = Array.new(4) do |row|
        Array.new(4) do |column|
          4.times.inject(0.0) { |sum, index| sum + @matrix[row][index] * other.matrix[row][index] }
        end
      end
      self.class.new(rows)
    end

    def inverse
      raise 'test fake only supports identity parent transforms' unless @matrix == IDENTITY

      self.class.new
    end

    def apply(point)
      values = [point.x, point.y, point.z, 1.0]
      result = 3.times.map do |row|
        4.times.inject(0.0) { |sum, index| sum + @matrix[row][index] * values[index] }
      end
      Point.new(*result)
    end

    def matrix
      @matrix
    end

    def xaxis
      Vector.new(@matrix[0][0], @matrix[1][0], @matrix[2][0])
    end

    def yaxis
      Vector.new(@matrix[0][1], @matrix[1][1], @matrix[2][1])
    end

    def zaxis
      Vector.new(@matrix[0][2], @matrix[1][2], @matrix[2][2])
    end
  end

  class Bounds
    def initialize(minimum, maximum)
      @minimum = minimum
      @maximum = maximum
    end

    def corner(index)
      x = (index & 1).zero? ? @minimum[0] : @maximum[0]
      y = (index & 2).zero? ? @minimum[1] : @maximum[1]
      z = (index & 4).zero? ? @minimum[2] : @maximum[2]
      Point.new(x, y, z)
    end
  end

  class Entities
    def initialize
      @items = []
    end

    def add(entity)
      @items << entity
      entity
    end

    def to_a
      @items.dup
    end
  end

  class Group
    attr_reader :name, :entities, :transformation

    def initialize(name, min, max)
      @name = name
      @entities = Entities.new
      @bounds = Bounds.new(min, max)
      @transformation = Transformation.new
      @locked = false
    end

    def local_bounds
      @bounds
    end

    def transform!(transformation)
      @transformation = transformation * @transformation
      self
    end

    def locked?
      @locked
    end
  end

  class Model
    attr_reader :entities, :events

    def initialize
      @entities = Entities.new
      @events = []
    end

    def valid?
      true
    end

    def start_operation(name, disable_ui = false, *_rest)
      @events << [:start, name, disable_ui]
    end

    def commit_operation
      @events << [:commit]
    end

    def abort_operation
      @events << [:abort]
    end
  end

  class Session
    Status = Struct.new(:ok, :state, :code, :message, :next)

    def ruby_refusal
      nil
    end

    def status
      Status.new(true, 'active', nil, nil, nil)
    end

    def empty_document_next
      'Open or create a document.'
    end
  end

  class Attach
    def initialize(model)
      @model = model
    end

    def current_model
      @model
    end
  end

  def setup
    @previous_geom = Object.const_get(:Geom) if Object.const_defined?(:Geom)
    Object.send(:remove_const, :Geom) if Object.const_defined?(:Geom)
    geom = Module.new
    geom.const_set(:Point3d, Point)
    geom.const_set(:Transformation, Transformation)
    Object.const_set(:Geom, geom)

    @model = Model.new
    @cabinet = @model.entities.add(Group.new('AI_SZAFKA_800', [0, 0, 0], [31, 22, 28]))
    @front = @cabinet.entities.add(Group.new('Front_szuflady_1', [0, 0, 0], [14.5, 0.7, 224.7 / 25.4]))
    @cabinet.entities.add(Group.new('Other_part', [20, 0, 0], [30, 2, 10]))
    @tool = Tool.new(session: Session.new, attach: Attach.new(@model))
  end

  def teardown
    Object.send(:remove_const, :Geom) if Object.const_defined?(:Geom)
    Object.const_set(:Geom, @previous_geom) if @previous_geom
  end

  def parsed(result)
    JSON.parse(result[:content].first[:text])
  end

  def args(overrides = {})
    {
      'group_path' => 'AI_SZAFKA_800/Front_szuflady_1',
      'axis' => 'z',
      'target_size_mm' => 180.0
    }.merge(overrides)
  end

  def test_spec_exposes_exact_path_axis_and_millimetres
    spec = @tool.spec
    assert_equal 'resize_group', spec[:name]
    assert_equal %w[group_path axis target_size_mm], spec[:inputSchema][:required]
    assert_includes spec[:description], 'exact slash-separated hierarchy'
    assert_equal true, spec[:annotations][:destructiveHint]
    assert SchemaCheck.valid?(spec[:outputSchema], 'ok' => true, 'new_size_mm' => 180.0)
  end

  def test_resizes_nested_group_and_preserves_min_anchor_and_other_axes
    result = @tool.call(args)
    refute result[:isError], parsed(result).inspect
    body = parsed(result)
    assert_equal true, body['ok']
    assert_in_delta 224.7, body['old_size_mm'], 0.25
    assert_in_delta 180.0, body['new_size_mm'], 0.25
    assert_equal true, body['anchor_preserved']
    assert_equal true, body['other_axes_preserved']
    assert_equal 'passed', body['collision_check']
    assert_includes @model.events, [:start, 'MCP resize_group', true]
    assert_includes @model.events, [:commit]
    refute_includes @model.events, [:abort]
  end

  def test_collision_is_rejected_before_starting_an_undo_operation
    neighbor = Group.new('Neighbor', [0, 0, 9.0], [14.5, 0.7, 10.0])
    @cabinet.entities.add(neighbor)
    result = @tool.call(args('target_size_mm' => 300.0))
    assert result[:isError]
    assert_equal 'collision_detected', parsed(result)['error']
    assert_empty @model.events
    assert_in_delta 224.7 / 25.4, @front.transformation.apply(Point.new(0, 0, 1)).z - @front.transformation.apply(Point.new(0, 0, 0)).z, 1.0e-8
  end

  def test_missing_exact_path_is_rejected_without_mutation
    result = @tool.call(args('group_path' => 'AI_SZAFKA_800/Unknown'))
    assert result[:isError]
    assert_equal 'group_not_found', parsed(result)['error']
    assert_empty @model.events
  end

  def test_ambiguous_path_segment_is_rejected
    @model.entities.add(Group.new('AI_SZAFKA_800', [50, 0, 0], [80, 20, 20]))
    result = @tool.call(args)
    assert result[:isError]
    assert_equal 'ambiguous_group', parsed(result)['error']
    assert_empty @model.events
  end

  def test_unknown_arguments_are_rejected
    result = @tool.call(args('scale_everything' => true))
    assert result[:isError]
    assert_equal 'unknown_arguments', parsed(result)['error']
    assert_empty @model.events
  end
end
