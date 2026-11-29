@extends('setup.layout')
@section('body')
<div class="frame" style="display: block; padding: 28px 32px">
  @include('help.guide', ['g' => $g])
</div>
@endsection
