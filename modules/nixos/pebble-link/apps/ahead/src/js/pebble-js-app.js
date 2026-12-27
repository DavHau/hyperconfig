// Phone side of the faces: weather for where the phone is, from Open-Meteo
// (https://open-meteo.com, no key; data CC BY 4.0). Celsius.
// Sends when the face starts and when the watch asks (every 30 minutes).
// Plain ES5, one file, no modules: the faces are built without webpack.

var HOURS = 24;

// Sky numbers as in face.h
var CLEAR = 0, PARTLY = 1, CLOUDY = 2, FOG = 3, RAIN = 4, SNOW = 5, THUNDER = 6, CLEAR_NIGHT = 7, PARTLY_NIGHT = 8;

// WMO weather code -> sky
function sky(code, isDay) {
  if (code <= 1) return isDay ? CLEAR : CLEAR_NIGHT;
  if (code === 2) return isDay ? PARTLY : PARTLY_NIGHT;
  if (code === 3) return CLOUDY;
  if (code <= 48) return FOG;
  if (code >= 95) return THUNDER;
  if ((code >= 71 && code <= 77) || code === 85 || code === 86) return SNOW;
  return RAIN;
}

function url(latitude, longitude) {
  // Two decimals are about 1 km: enough for weather, and no exact position leaves the phone.
  return 'https://api.open-meteo.com/v1/forecast' +
    '?latitude=' + latitude.toFixed(2) + '&longitude=' + longitude.toFixed(2) +
    '&current=temperature_2m,weather_code,is_day' +
    '&hourly=temperature_2m,weather_code,is_day&forecast_hours=' + HOURS +
    '&daily=temperature_2m_max,temperature_2m_min&forecast_days=1' +
    '&timezone=auto&timeformat=unixtime&temperature_unit=celsius';
}

// Answer of the service -> message for the watch; throws when something is missing.
function message(answer, now) {
  var temps = [], skies = [], i, t;
  if (answer.hourly.time.length < HOURS) throw new Error('too few hours');
  for (i = 0; i < HOURS; i++) {
    t = Math.round(answer.hourly.temperature_2m[i]);
    temps.push(t & 0xff); // signed byte
    skies.push(sky(answer.hourly.weather_code[i], answer.hourly.is_day[i]));
  }
  var m = {
    NOW: Math.round(answer.current.temperature_2m),
    HIGH: Math.round(answer.daily.temperature_2m_max[0]),
    LOW: Math.round(answer.daily.temperature_2m_min[0]),
    SKY: sky(answer.current.weather_code, answer.current.is_day),
    AT: now,
    HOURS_FROM: answer.hourly.time[0],
    HOUR_TEMP: temps,
    HOUR_SKY: skies
  };
  for (var k in m) {
    if (typeof m[k] === 'number' && isNaN(m[k])) throw new Error('no value for ' + k);
  }
  return m;
}

function fetchWeather(latitude, longitude, done) {
  var request = new XMLHttpRequest();
  request.open('GET', url(latitude, longitude));
  request.timeout = 20000;
  request.onload = function () {
    var m;
    try {
      if (request.status !== 200) throw new Error('HTTP ' + request.status);
      m = message(JSON.parse(request.responseText), Math.floor(Date.now() / 1000));
    } catch (e) {
      return done(e);
    }
    done(null, m);
  };
  request.onerror = request.ontimeout = function () { done(new Error('no connection')); };
  request.send();
}

var busy = false;

function update() {
  if (busy) return;
  busy = true;
  function finish(error) {
    busy = false;
    if (error) console.log('weather: ' + (error.message || error)); // the watch asks again in 5 minutes
  }
  function at(latitude, longitude) {
    fetchWeather(latitude, longitude, function (error, m) {
      if (error) return finish(error);
      Pebble.sendAppMessage(m, function () { finish(); }, function () { finish('the watch did not take it'); });
    });
  }
  navigator.geolocation.getCurrentPosition(function (p) {
    localStorage.setItem('place', JSON.stringify([p.coords.latitude, p.coords.longitude]));
    at(p.coords.latitude, p.coords.longitude);
  }, function (error) {
    var last = localStorage.getItem('place'); // better the last place than no weather
    if (!last) return finish(error);
    last = JSON.parse(last);
    at(last[0], last[1]);
  }, { enableHighAccuracy: false, timeout: 15000, maximumAge: 30 * 60 * 1000 });
}

Pebble.addEventListener('ready', update);
Pebble.addEventListener('appmessage', update);
