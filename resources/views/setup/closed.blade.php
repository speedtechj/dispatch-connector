@extends('setup.layout')
@section('body')
<div class="frame"><main>
  <span class="kicker">Setup</span>
  <h1>Setup is closed</h1>
  <p class="lead">{{ $why }}</p>
  <div class="foot"><a class="btn btn-plain" href="/admin">Open the admin</a></div>
</main></div>
@endsection
